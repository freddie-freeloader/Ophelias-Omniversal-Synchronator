;;; Peer lifecycle: start CapTP on the Veilid netlayer and run share/join
;;; or a multi-folder config on one shared vat and Veilid node.

(define-module (synchronator peer)
  #:use-module (rnrs bytevectors)
  #:use-module (srfi srfi-1)
  #:use-module (goblins)
  #:use-module (goblins vat)
  #:use-module (goblins actor-lib on)
  #:use-module (goblins ocapn captp)
  #:use-module (goblins ocapn ids)
  #:use-module (synchronator bridge)
  #:use-module (synchronator identity)
  #:use-module (synchronator netlayer)
  #:use-module (synchronator sync)
  #:use-module (synchronator fs)
  #:use-module (synchronator status)
  #:use-module (synchronator ui)
  #:use-module (synchronator config)
  #:export (run-share run-join run-config wait-vow))

(define (wait-vow vat vow timeout-s)
  (let ((box (list 'pending)))
    (with-vat vat
      (on vow
          (lambda (value) (set-car! box value))
          #:catch (lambda (err) (set-car! box (cons 'error err)))))
    (let loop ((left timeout-s))
      (cond
       ((eq? (car box) 'pending)
        (when (<= left 0)
          (error "timed out waiting for promise"))
        (usleep 50000)
        (loop (- left 0.05)))
       ((and (pair? (car box)) (eq? (caar box) 'error))
        (error "promise broken" (cdar box)))
       (else (car box))))))

(define (publish-route! bridge record-key owner blob)
  (bridge-dht-publish bridge record-key owner blob)
  (format #t "published Veilid route blob to DHT ~a (~a bytes)\n"
          record-key (bytevector-length blob))
  (force-output)
  (status-set! 'dht-record record-key)
  (status-set! 'dht-published #t)
  (status-set! 'dht-published-at (current-time))
  (status-set! 'dht-status "published")
  (status-log! "route" "published Veilid route blob to DHT"))

(define (ensure-share-dht! bridge state-dir)
  (let* ((saved (load-dht-identity state-dir))
         (ensured (if saved
                      (bridge-dht-ensure bridge
                                         #:record-key (car saved)
                                         #:owner (cdr saved))
                      (bridge-dht-ensure bridge)))
         (record-key (car ensured))
         (owner (cdr ensured)))
    (save-dht-identity state-dir record-key owner)
    (format #t "DHT record ready: ~a\n" record-key)
    (force-output)
    (status-set! 'dht-record record-key)
    (status-set! 'dht-status "ready")
    (status-log! "dht" "DHT record ready")
    (cons record-key owner)))

(define (maybe-start-ui! ui-port)
  (when ui-port
    (start-ui-server! (parse-ui-port ui-port))))

(define (start-peer state-dir socket-path)
  (ensure-directory-tree state-dir)
  (format #t "connecting to veilid-bridge at ~a\n" socket-path)
  (force-output)
  (let ((bridge (bridge-connect socket-path)))
    (status-set-bridge! bridge)
    (format #t "waiting for Veilid attachment\n")
    (force-output)
    (let ((attached (bridge-wait-attached bridge 120000)))
      (format #t "Veilid attached: ~a public_internet_ready=~a\n"
              (cdr (assoc "state" attached))
              (cdr (assoc "public_internet_ready" attached)))
      (force-output)
      (status-set! 'attached #t)
      (status-set! 'veilid-state (cdr (assoc "state" attached)))
      (status-set! 'public-internet-ready
                   (eq? (cdr (assoc "public_internet_ready" attached)) #t))
      (status-log! "veilid" "Veilid attached"))
    (format #t "allocating private route\n")
    (force-output)
    (call-with-values (lambda () (bridge-new-route bridge))
      (lambda (route-id route-blob)
        (format #t "private route ready (~a bytes)\n" (bytevector-length route-blob))
        (force-output)
        (status-set! 'route-ready #t)
        (status-set! 'route-bytes (bytevector-length route-blob))
        (status-log! "route" "private route ready")
        (let* ((designator (load-or-create-designator state-dir))
               (vat (spawn-vat #:name "synchronator")))
          (values bridge vat designator route-blob route-id))))))

(define* (spawn-network vat bridge designator route-blob route-id
                        #:key dht-key publish-route!)
  (with-vat vat
    (let* ((netlayer (spawn ^veilid-netlayer bridge designator route-blob route-id vat
                            #:dht-key dht-key
                            #:publish-route! publish-route!))
           (mycapn (spawn-mycapn netlayer)))
      (values netlayer mycapn))))

(define (register-or-restore mycapn obj saved-ref)
  (if saved-ref
      (let* ((registry ($ mycapn 'get-registry))
             (swiss (sturdyref-swiss saved-ref)))
        ($ registry 'register obj swiss)
        saved-ref)
      (ocapn-id->string ($ mycapn 'register obj 'veilid))))

(define (mint-sturdyref vat mycapn obj saved-ref)
  (if saved-ref
      (with-vat vat
        (register-or-restore mycapn obj saved-ref))
      (ocapn-id->string
       (wait-vow vat
                 (with-vat vat
                   ($ mycapn 'register obj 'veilid))
                 30))))

(define* (register-share-folder! vat mycapn folder saved
                                 #:optional folder-id folder-label)
  (let* ((host+ro
          (with-vat vat
            (let ((host (spawn ^folder-host folder folder-id folder-label)))
              (list host (read-only-facet host)))))
         (rw-sref (mint-sturdyref vat mycapn (car host+ro) (and saved (cdr saved))))
         (ro-sref (mint-sturdyref vat mycapn (cadr host+ro) (and saved (car saved)))))
    (cons ro-sref rw-sref)))

(define (run-share folder state-dir socket-path refs-path . maybe-ui)
  (ensure-directory folder)
  (status-init! `((mode . "share")
                  (folder . ,folder)
                  (access . "read-write")
                  (dht-status . "idle")))
  (maybe-start-ui! (and (pair? maybe-ui) (car maybe-ui)))
  (call-with-values (lambda () (start-peer state-dir socket-path))
    (lambda (bridge vat designator route-blob route-id)
      (let* ((dht (ensure-share-dht! bridge state-dir))
             (record-key (car dht))
             (owner (cdr dht)))
        (publish-route! bridge record-key owner route-blob)
        (call-with-values
            (lambda ()
              (spawn-network vat bridge designator route-blob route-id
                             #:dht-key record-key
                             #:publish-route!
                             (lambda (blob)
                               (publish-route! bridge record-key owner blob))))
          (lambda (netlayer mycapn)
            (let* ((saved (load-sturdyrefs state-dir))
                   (refs (register-share-folder! vat mycapn folder saved))
                   (ro-sref (car refs))
                   (rw-sref (cdr refs))
                   (text (format #f "read-only: ~a\nread-write: ~a\n"
                                 ro-sref rw-sref)))
              (save-sturdyrefs state-dir ro-sref rw-sref)
              (status-set! 'sturdyref-ro ro-sref)
              (status-set! 'sturdyref-rw rw-sref)
              (status-log! "share" "minted sturdyrefs")
              (display text)
              (force-output)
              (when refs-path
                (write-text-file refs-path text)))
            (format #t "sharing ~a\n" folder)
            (force-output)
            (status-log! "share" (string-append "sharing " folder))
            (let loop ()
              (sleep 3600)
              (loop))))))))

(define (enliven-remote vat mycapn sturdyref timeout-s)
  (wait-vow vat
            (with-vat vat
              ($ mycapn 'enliven (string->ocapn-id sturdyref)))
            timeout-s))

(define (sturdyref-designator sturdyref)
  (ocapn-peer-designator
   (ocapn-sturdyref-peer (string->ocapn-id sturdyref))))

(define (assert-join-access mode access)
  (when (and (string=? mode "read-only") (not (eq? access 'read)))
    (error "read-only join received a writable capability" access))
  (when (and (string=? mode "read-write") (not (eq? access 'read-write)))
    (error "read-write join received a non-writable capability" access)))

(define (run-join folder state-dir socket-path sturdyref mode . maybe-ui)
  (ensure-directory folder)
  (ensure-directory-tree state-dir)
  (status-init! `((mode . "join")
                  (folder . ,folder)
                  (access . ,mode)
                  (sturdyref-connected . ,sturdyref)
                  (dht-status . "idle")))
  (let ((hint (sturdyref-dht-hint sturdyref)))
    (when hint
      (status-set! 'dht-record (hint->dht-key hint))))
  (maybe-start-ui! (and (pair? maybe-ui) (car maybe-ui)))
  (call-with-values (lambda () (start-peer state-dir socket-path))
    (lambda (bridge vat designator route-blob route-id)
      (call-with-values (lambda () (spawn-network vat bridge designator route-blob route-id))
        (lambda (netlayer mycapn)
          (define remote #f)
          (define (connect!)
            (with-vat vat
              ($ netlayer 'reset-sessions))
            ;; Give CapTP a moment to sever the halted sessions so mycapn
            ;; does not reuse a dead connection to the same sturdyref location.
            (sleep 1)
            (set! remote (enliven-remote vat mycapn sturdyref 180))
            (let ((access (wait-vow vat
                                    (with-vat vat (<- remote 'access))
                                    60)))
              (format #t "enlivened remote folder capability (~a)\n" access)
              (force-output)
              (status-set! 'access (if (eq? access 'read) "read-only" "read-write"))
              (status-log! "join" (format #f "enlivened remote folder capability (~a)" access))
              (assert-join-access mode access)
              access))
          (connect!)
          (let loop ()
            (catch #t
              (lambda ()
                (sync-once vat remote folder state-dir
                           #:peer-label mode))
              (lambda (key . args)
                (format (current-error-port) "sync error: ~a ~a\n" key args)
                (force-output (current-error-port))
                (status-log! "error" "sync error; reconnecting")
                (catch #t
                  (lambda ()
                    (format #t "reconnecting with the original sturdyref\n")
                    (force-output)
                    (status-log! "route" "reconnecting with the original sturdyref")
                    (connect!))
                  (lambda (reconnect-key . reconnect-args)
                    (format (current-error-port)
                            "reconnect failed: ~a ~a\n"
                            reconnect-key reconnect-args)
                    (force-output (current-error-port))
                    (status-log! "error" "reconnect failed")))))
            (sleep 1)
            (loop)))))))

(define (share-refs-text folders-and-refs)
  (call-with-output-string
   (lambda (port)
     (for-each
      (lambda (item)
        (let ((folder (car item))
              (ro (cadr item))
              (rw (caddr item)))
          (format port "folder: ~a\n" (folder-id folder))
          (format port "read-only: ~a\n" ro)
          (format port "read-write: ~a\n" rw)))
      folders-and-refs))))

(define (connect-join-folder! vat mycapn folder remote-box)
  (let* ((id (folder-id folder))
         (name (folder-name folder))
         (sturdyref (folder-sturdyref folder))
         (mode (folder-access folder))
         (remote (enliven-remote vat mycapn sturdyref 180))
         (access (wait-vow vat
                           (with-vat vat (<- remote 'access))
                           60)))
    (set-car! remote-box remote)
    (format #t "folder ~a enlivened remote capability (~a)\n" id access)
    (force-output)
    (status-set-folder! id 'access (if (eq? access 'read) "read-only" "read-write"))
    (status-log! "join"
                 (format #f "~a: enlivened remote folder capability (~a)" name access)
                 id)
    (assert-join-access mode access)
    remote))

(define (join-states-for-designator join-states designator)
  (filter (lambda (item)
            (string=? (sturdyref-designator (folder-sturdyref (car item)))
                      designator))
          join-states))

(define (reconnect-join-group! vat netlayer mycapn join-states designator)
  ;; Folders that join the same remote peer share one CapTP session.
  ;; Reset that peer once, then re-enliven every folder on it.
  (with-vat vat
    ($ netlayer 'reset-sessions-for designator))
  (sleep 1)
  (for-each
   (lambda (item)
     (set-car! (cdr item) #f)
     (connect-join-folder! vat mycapn (car item) (cdr item)))
   (join-states-for-designator join-states designator)))

(define (sync-join-folder! vat netlayer mycapn state-dir join-states folder remote-box)
  (let ((id (folder-id folder))
        (path (folder-path folder))
        (mode (folder-access folder))
        (designator (sturdyref-designator (folder-sturdyref folder)))
        (index-dir (folder-index-dir state-dir (folder-id folder))))
    (catch #t
      (lambda ()
        (unless (car remote-box)
          (connect-join-folder! vat mycapn folder remote-box))
        (sync-once vat (car remote-box) path index-dir
                   #:peer-label mode
                   #:folder-id id
                   #:folder-label (folder-name folder)))
      (lambda (key . args)
        (format (current-error-port) "folder ~a sync error: ~a ~a\n" id key args)
        (force-output (current-error-port))
        (status-log! "error" (string-append (folder-name folder) ": sync error; reconnecting") id)
        (catch #t
          (lambda ()
            (format #t "folder ~a reconnecting with the original sturdyref\n" id)
            (force-output)
            (status-log! "route"
                         (string-append (folder-name folder)
                                        ": reconnecting with the original sturdyref")
                         id)
            (reconnect-join-group! vat netlayer mycapn join-states designator))
          (lambda (reconnect-key . reconnect-args)
            (format (current-error-port)
                    "folder ~a reconnect failed: ~a ~a\n"
                    id reconnect-key reconnect-args)
            (force-output (current-error-port))
            (status-log! "error"
                         (string-append (folder-name folder) ": reconnect failed")
                         id)))))))

(define* (run-config config-path socket-path #:key refs-path ui-port)
  (let* ((config (load-config config-path))
         (state-dir (config-state config))
         (folders (config-folders config))
         (poll (config-poll-interval config))
         (ui (or ui-port (config-ui-port config)))
         (share-folders (filter folder-share? folders))
         (join-folders (filter folder-join? folders)))
    (ensure-directory-tree state-dir)
    (for-each (lambda (folder)
                (ensure-directory-tree (folder-path folder)))
              folders)
    (status-init! `((mode . "multi")
                    (folder . ,(if (= (length folders) 1)
                                   (folder-path (car folders))
                                   state-dir))
                    (access . ,(if (and (= (length folders) 1)
                                        (folder-join? (car folders)))
                                   (folder-access (car folders))
                                   "read-write"))
                    (dht-status . "idle")))
    (when (= (length folders) 1)
      (status-set! 'mode (folder-mode (car folders)))
      (status-set! 'folder (folder-path (car folders))))
    (for-each
     (lambda (folder)
       (status-upsert-folder!
        (folder-id folder)
        `((id . ,(folder-id folder))
          (name . ,(folder-name folder))
          (mode . ,(folder-mode folder))
          (path . ,(folder-path folder))
          (access . ,(if (folder-share? folder) "read-write" (folder-access folder)))
          (sturdyref-connected . ,(and (folder-join? folder)
                                       (folder-sturdyref folder))))))
     folders)
    (maybe-start-ui! ui)
    (call-with-values (lambda () (start-peer state-dir socket-path))
      (lambda (bridge vat designator route-blob route-id)
        (let ((dht (and (pair? share-folders)
                        (ensure-share-dht! bridge state-dir))))
          (when dht
            (publish-route! bridge (car dht) (cdr dht) route-blob))
          (call-with-values
              (lambda ()
                (if dht
                    (spawn-network vat bridge designator route-blob route-id
                                   #:dht-key (car dht)
                                   #:publish-route!
                                   (lambda (blob)
                                     (publish-route! bridge (car dht) (cdr dht) blob)))
                    (spawn-network vat bridge designator route-blob route-id)))
            (lambda (netlayer mycapn)
              (let ((minted
                     (map
                      (lambda (folder)
                        (let* ((id (folder-id folder))
                               (saved (load-folder-sturdyrefs state-dir id))
                               (refs (register-share-folder! vat mycapn
                                                             (folder-path folder)
                                                             saved
                                                             id
                                                             (folder-name folder)))
                               (ro-sref (car refs))
                               (rw-sref (cdr refs)))
                          (save-folder-sturdyrefs state-dir id ro-sref rw-sref)
                          (status-set-folder! id 'sturdyref-ro ro-sref)
                          (status-set-folder! id 'sturdyref-rw rw-sref)
                          (status-log! "share"
                                       (string-append (folder-name folder)
                                                      ": minted sturdyrefs")
                                       id)
                          (format #t "folder ~a\nread-only: ~a\nread-write: ~a\n"
                                  id ro-sref rw-sref)
                          (force-output)
                          (list folder ro-sref rw-sref)))
                      share-folders)))
                (when (and refs-path (pair? minted))
                  (write-text-file refs-path (share-refs-text minted)))
                (when (and (= (length folders) 1) (pair? minted))
                  (status-set! 'sturdyref-ro (cadr (car minted)))
                  (status-set! 'sturdyref-rw (caddr (car minted))))
                (when (and (= (length folders) 1) (folder-join? (car folders)))
                  (status-set! 'sturdyref-connected
                               (folder-sturdyref (car folders))))
                (for-each
                 (lambda (folder)
                   (format #t "sharing ~a (~a)\n"
                           (folder-path folder) (folder-id folder))
                   (force-output)
                   (status-log! "share"
                                (string-append "sharing " (folder-path folder))
                                (folder-id folder)))
                 share-folders)
                (let ((join-states
                       (map (lambda (folder) (cons folder (list #f)))
                            join-folders)))
                  (for-each
                   (lambda (item)
                     (connect-join-folder! vat mycapn (car item) (cdr item)))
                   join-states)
                  (if (pair? join-folders)
                      (let loop ()
                        (for-each
                         (lambda (item)
                           (sync-join-folder! vat netlayer mycapn state-dir
                                              join-states
                                              (car item) (cdr item)))
                         join-states)
                        (sleep poll)
                        (loop))
                      (let loop ()
                        (sleep 3600)
                        (loop))))))))))))
