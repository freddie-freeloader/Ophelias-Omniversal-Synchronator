;;; Peer lifecycle: start CapTP on the Veilid netlayer and run share/join.

(define-module (synchronator peer)
  #:use-module (rnrs bytevectors)
  #:use-module (goblins)
  #:use-module (goblins vat)
  #:use-module (goblins actor-lib on)
  #:use-module (goblins ocapn captp)
  #:use-module (goblins ocapn ids)
  #:use-module (synchronator bridge)
  #:use-module (synchronator netlayer)
  #:use-module (synchronator sync)
  #:use-module (synchronator fs)
  #:export (run-share run-join wait-vow))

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

(define (load-or-create-designator state-dir)
  (let ((path (join-path state-dir "designator")))
    (if (file-exists? path)
        (string-trim-both (read-text-file path))
        (let ((designator (make-veilid-designator)))
          (write-text-file path designator)
          designator))))

(define (start-peer state-dir socket-path)
  (ensure-directory state-dir)
  (format #t "connecting to veilid-bridge at ~a\n" socket-path)
  (force-output)
  (let ((bridge (bridge-connect socket-path)))
    (format #t "waiting for Veilid attachment\n")
    (force-output)
    (let ((attached (bridge-wait-attached bridge 120000)))
      (format #t "Veilid attached: ~a public_internet_ready=~a\n"
              (cdr (assoc "state" attached))
              (cdr (assoc "public_internet_ready" attached)))
      (force-output))
    (format #t "allocating private route\n")
    (force-output)
    (call-with-values (lambda () (bridge-new-route bridge))
      (lambda (route-id route-blob)
        (format #t "private route ready (~a bytes)\n" (bytevector-length route-blob))
        (force-output)
        (let* ((designator (load-or-create-designator state-dir))
               (vat (spawn-vat #:name "synchronator")))
          (values bridge vat designator route-blob route-id))))))

(define (spawn-network vat bridge designator route-blob route-id)
  (with-vat vat
    (let* ((netlayer (spawn ^veilid-netlayer bridge designator route-blob route-id vat))
           (mycapn (spawn-mycapn netlayer)))
      (values netlayer mycapn))))

(define (run-share folder state-dir socket-path refs-path)
  (ensure-directory folder)
  (call-with-values (lambda () (start-peer state-dir socket-path))
    (lambda (bridge vat designator route-blob route-id)
      (call-with-values (lambda () (spawn-network vat bridge designator route-blob route-id))
        (lambda (netlayer mycapn)
          (let* ((host+ro
                  (with-vat vat
                    (let ((host (spawn ^folder-host folder)))
                      (list host (read-only-facet host)))))
                 (rw-sref (wait-vow vat
                                    (with-vat vat
                                      ($ mycapn 'register (car host+ro) 'veilid))
                                    30))
                 (ro-sref (wait-vow vat
                                    (with-vat vat
                                      ($ mycapn 'register (cadr host+ro) 'veilid))
                                    30))
                 (text (format #f "read-only: ~a\nread-write: ~a\n"
                               (ocapn-id->string ro-sref)
                               (ocapn-id->string rw-sref))))
            (display text)
            (force-output)
            (when refs-path
              (write-text-file refs-path text)))
          (format #t "sharing ~a\n" folder)
          (force-output)
          (let loop ()
            (sleep 3600)
            (loop)))))))

(define (run-join folder state-dir socket-path sturdyref mode)
  (ensure-directory folder)
  (ensure-directory state-dir)
  (call-with-values (lambda () (start-peer state-dir socket-path))
    (lambda (bridge vat designator route-blob route-id)
      (call-with-values (lambda () (spawn-network vat bridge designator route-blob route-id))
        (lambda (netlayer mycapn)
          (let ((remote (wait-vow vat
                                  (with-vat vat
                                    ($ mycapn 'enliven (string->ocapn-id sturdyref)))
                                  180)))
            (let ((access (wait-vow vat
                                    (with-vat vat (<- remote 'access))
                                    60)))
              (format #t "enlivened remote folder capability (~a)\n" access)
              (force-output)
              (when (and (string=? mode "read-only") (not (eq? access 'read)))
                (error "read-only join received a writable capability" access))
              (when (and (string=? mode "read-write") (not (eq? access 'read-write)))
                (error "read-write join received a non-writable capability" access)))
            (let loop ()
              (catch #t
                (lambda ()
                  (sync-once vat remote folder state-dir
                             #:peer-label mode))
                (lambda (key . args)
                  (format (current-error-port) "sync error: ~a ~a\n" key args)
                  (force-output (current-error-port))))
              (sleep 1)
              (loop))))))))
