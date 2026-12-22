;;; OCapN netlayer that carries CapTP over Veilid private routes.
;;;
;;; CapTP expects an ordered, reliable byte stream. Veilid app messages are
;;; datagrams of at most 32768 bytes, so this netlayer:
;;;   - frames and chunks CapTP payloads
;;;   - sends each frame with app_call and waits for an ack
;;;   - retries and re-imports a private route when Veilid loses it
;;;   - resolves DHT-backed sturdyrefs to the latest published route blob
;;;   - drops duplicate chunk deliveries

(define-module (synchronator netlayer)
  #:use-module (ice-9 match)
  #:use-module (ice-9 threads)
  #:use-module (rnrs bytevectors)
  #:use-module (goblins)
  #:use-module (goblins vat)
  #:use-module (goblins actor-lib methods)
  #:use-module (goblins actor-lib inbox)
  #:use-module (goblins actor-lib on)
  #:use-module (goblins ocapn ids)
  #:use-module (goblins contrib syrup)
  #:use-module (goblins utils hashmap)
  #:use-module (goblins utils base32)
  #:use-module (goblins contrib base64)
  #:use-module (synchronator bridge)
  #:use-module (synchronator framing)
  #:use-module (synchronator bytes)
  #:use-module (synchronator status)
  #:export (^veilid-netlayer
            make-veilid-designator
            route-blob->hint
            hint->route-blob
            dht-key->hint
            hint->dht-key))

(define (make-veilid-designator)
  (base32-encode (random-bytes 32)))

(define (route-blob->hint blob)
  (base64-encode blob #:alphabet base64-url-alphabet #:padding? #f))

(define (hint->route-blob hint)
  (base64-decode hint #:alphabet base64-url-alphabet #:padding? #f))

(define (dht-key->hint record-key)
  (base64-encode (utf8->bv record-key)
                 #:alphabet base64-url-alphabet
                 #:padding? #f))

(define (hint->dht-key hint)
  (bv->utf8 (base64-decode hint
                           #:alphabet base64-url-alphabet
                           #:padding? #f)))

(define (our-peer designator route-blob dht-key)
  (make-ocapn-peer
   'veilid designator
   (if dht-key
       (hashmap ("dht" (dht-key->hint dht-key)))
       (hashmap ("route" (route-blob->hint route-blob))))))

(define ack-ok (utf8->bv "ok"))

(define (dead-route-id? dead-routes route-id)
  (cond
   ((not dead-routes) #f)
   ((vector? dead-routes)
    (let loop ((i 0))
      (cond
       ((= i (vector-length dead-routes)) #f)
       ((equal? (vector-ref dead-routes i) route-id) #t)
       (else (loop (1+ i))))))
   ((list? dead-routes) (and (member route-id dead-routes) #t))
   (else #f)))

(define (^session-io bcom send-bytes)
  (define-values (incoming-read incoming-write incoming-stop)
    (spawn-inbox))
  (define halt? #f)
  (methods
   [(deliver bytes)
    (<-np incoming-write bytes)]
   [(read-message unmarshallers)
    (on (<- incoming-read)
        (lambda (bytes)
          (if (eof-object? bytes)
              bytes
              (syrup-decode bytes #:unmarshallers unmarshallers)))
        #:promise? #t)]
   [(write-message msg marshallers)
    (unless halt?
      (send-bytes (syrup-encode msg #:marshallers marshallers)))]
   [(halt)
    (set! halt? #t)
    (<-np incoming-write the-eof-object)
    (<-np incoming-stop)]))

(define* (^veilid-netlayer bcom bridge designator route-blob route-id vat
                           #:key dht-key publish-route!)
  (define location (our-peer designator route-blob dht-key))
  (define our-route-blob route-blob)
  (define our-route-id route-id)
  (define sessions (make-hash-table))
  (define routes (make-hash-table))
  (define remote-dht (make-hash-table))
  (define pending-chunks (make-hash-table))
  (define seen-chunks (make-hash-table))
  (define reassembler (make-reassembler))
  (define conn-establisher #f)
  (define next-msg-id 1)
  (define route-mutex (make-mutex))
  (define send-mutex (make-mutex))
  (define send-cv (make-condition-variable))
  (define send-queue '())
  (define sender-alive #t)

  (define (session-key session)
    (hex-encode session))

  (define (chunk-key session msg-id chunk-index)
    (string-append (session-key session) ":"
                   (number->string msg-id) ":"
                   (number->string chunk-index)))

  (define (current-route-blob)
    (with-mutex route-mutex our-route-blob))

  (define (resolve-dht-blob record-key)
    (let loop ((attempt 1))
      (catch #t
        (lambda ()
          (bridge-dht-get bridge record-key #t))
        (lambda (key . args)
          (if (>= attempt 8)
              (apply throw key args)
              (begin
                (sleep 2)
                (loop (1+ attempt))))))))

  (define (refresh-remote-blob! remote-designator)
    (let ((record-key (hash-ref remote-dht remote-designator)))
      (and record-key
           (catch #t
             (lambda ()
               (resolve-dht-blob record-key))
             (lambda (key . args)
               (format (current-error-port)
                       "DHT route refresh failed for ~a: ~a ~a\n"
                       remote-designator key args)
               (force-output (current-error-port))
               (status-log! "route" "DHT route refresh failed")
               #f)))))

  (define (lookup-route designator* blob)
    (with-mutex route-mutex
      (let ((cached (hash-ref routes designator*)))
        (or cached
            (let ((imported (bridge-import-route bridge blob)))
              (hash-set! routes designator* imported)
              imported)))))

  (define (forget-route designator*)
    (with-mutex route-mutex
      (hash-remove! routes designator*)))

  (define (enqueue-frame remote-designator remote-blob-box frame)
    (with-mutex send-mutex
      (set! send-queue
            (append send-queue
                    (list (list remote-designator remote-blob-box frame))))
      (signal-condition-variable send-cv)))

  (define (halt-sessions-for designator*)
    (hash-for-each
     (lambda (key value)
       (when (and (pair? value) (equal? (cadr value) designator*))
         (<-np (car value) 'halt)
         (hash-remove! sessions key)))
     sessions))

  (define (deliver-frame remote-designator remote-blob-box frame)
    (let loop ((attempt 1))
      (catch #t
        (lambda ()
          (let* ((remote-route (lookup-route remote-designator
                                             (car remote-blob-box)))
                 (reply (bridge-app-call bridge remote-route frame))
                 (answer (b64->bv (cdr (assoc "reply" reply)))))
            (unless (bytevector=? answer ack-ok)
              (error "remote Veilid peer did not ack frame"))))
        (lambda (key . args)
          (forget-route remote-designator)
          (let ((fresh (refresh-remote-blob! remote-designator)))
            (when (and fresh (bytevector? fresh))
              (set-car! remote-blob-box fresh)
              (status-set! 'dht-status "resolved")
              (status-log! "route" "route refreshed from DHT")))
          (if (>= attempt 10)
              (begin
                (format (current-error-port)
                        "Veilid send failed after ~a attempts: ~a ~a\n"
                        attempt key args)
                (force-output (current-error-port))
                (halt-sessions-for remote-designator))
              (begin
                (usleep (* attempt 200000))
                (loop (1+ attempt))))))))

  (call-with-new-thread
   (lambda ()
     (let loop ()
       (when sender-alive
         (let ((item #f))
           (with-mutex send-mutex
             (let wait ()
               (cond
                ((pair? send-queue)
                 (set! item (car send-queue))
                 (set! send-queue (cdr send-queue)))
                (sender-alive
                 (wait-condition-variable send-cv send-mutex)
                 (wait)))))
           (when item
             (deliver-frame (car item) (cadr item) (caddr item)))
           (loop))))))

  (define (send-captp remote-designator remote-blob-box session bytes)
    (let* ((chunks (chunk-payload bytes))
           (count (length chunks))
           (msg-id next-msg-id))
      (set! next-msg-id (1+ next-msg-id))
      (let loop ((i 0) (rest chunks))
        (unless (null? rest)
          (enqueue-frame remote-designator remote-blob-box
                         (encode-frame frame-type-captp session msg-id i count (car rest)))
          (loop (1+ i) (cdr rest))))))

  (define (ensure-session session remote-designator remote-blob incoming? dht-record)
    (let ((key (session-key session)))
      (or (hash-ref sessions key)
          (let* ((blob-box (list remote-blob))
                 (io (spawn ^session-io
                            (lambda (bytes)
                              (send-captp remote-designator blob-box session bytes))))
                 (remote-loc (make-ocapn-peer
                              'veilid remote-designator
                              (if dht-record
                                  (hashmap ("dht" (dht-key->hint dht-record)))
                                  (hashmap ("route" (route-blob->hint remote-blob)))))))
            (when dht-record
              (hash-set! remote-dht remote-designator dht-record))
            (lookup-route remote-designator remote-blob)
            (hash-set! sessions key
                       (list io remote-designator blob-box remote-loc dht-record))
            (when incoming?
              (unless conn-establisher
                (error "incoming session before netlayer setup"))
              (<-np conn-establisher io remote-loc))
            (list io remote-designator blob-box remote-loc dht-record)))))

  (define (flush-pending! session io)
    (let ((queued (hash-ref pending-chunks (session-key session) '())))
      (hash-remove! pending-chunks (session-key session))
      (for-each (lambda (bytes) (<-np io 'deliver bytes))
                (reverse queued))))

  (define (handle-payload payload)
    (match (decode-frame payload)
      ((type session msg-id chunk-index chunk-count body)
       (cond
        ((= type frame-type-hello)
         (call-with-values (lambda () (decode-hello body))
           (lambda (remote-designator remote-blob)
             (let* ((existing (hash-ref sessions (session-key session)))
                    (info (ensure-session session remote-designator remote-blob
                                          (not existing)
                                          (hash-ref remote-dht remote-designator))))
               (unless existing
                 (format (current-error-port) "hello from ~a\n" remote-designator)
                 (force-output (current-error-port)))
               (flush-pending! session (car info))))))
        ((= type frame-type-captp)
         (let ((key (chunk-key session msg-id chunk-index)))
           (unless (hash-ref seen-chunks key)
             (hash-set! seen-chunks key #t)
             (let ((complete (reassembler-add! reassembler session msg-id
                                              chunk-index chunk-count body)))
               (when complete
                 (let ((info (hash-ref sessions (session-key session))))
                   (if info
                       (<-np (car info) 'deliver complete)
                       (hash-set! pending-chunks (session-key session)
                                  (cons complete
                                        (hash-ref pending-chunks
                                                  (session-key session)
                                                  '()))))))))))
        (else
         (error "unknown frame type" type))))))

  (define (accept-frame payload)
    (call-with-vat vat
      (lambda ()
        (handle-payload payload))))

  (define (rotate-our-route!)
    (format (current-error-port) "local Veilid route died; allocating a new private route\n")
    (force-output (current-error-port))
    (status-log! "route" "local Veilid route died; allocating a new private route")
    (call-with-values (lambda () (bridge-new-route bridge))
      (lambda (new-id new-blob)
        (with-mutex route-mutex
          (set! our-route-id new-id)
          (set! our-route-blob new-blob)
          (hash-clear! routes))
        (status-set! 'route-ready #t)
        (status-set! 'route-bytes (bytevector-length new-blob))
        (when publish-route!
          (catch #t
            (lambda ()
              (publish-route! new-blob)
              (format (current-error-port)
                      "published rotated route blob to DHT (~a bytes)\n"
                      (bytevector-length new-blob))
              (force-output (current-error-port))
              (status-set! 'dht-published #t)
              (status-set! 'dht-published-at (current-time))
              (status-set! 'dht-status "published")
              (status-log! "route" "published rotated route blob to DHT"))
            (lambda (key . args)
              (format (current-error-port)
                      "failed to publish rotated route: ~a ~a\n" key args)
              (force-output (current-error-port))
              (status-log! "route" "failed to publish rotated route")))))))

  (bridge-set-event-handler!
   bridge
   (lambda (event)
     (let ((kind (cdr (assoc "event" event))))
       (cond
        ((equal? kind "app_call")
         (let ((payload (cdr (assoc "payload" event)))
               (call-id (cdr (assoc "call_id" event))))
           (catch #t
             (lambda ()
               (when payload
                 (accept-frame (b64->bv payload)))
               (bridge-app-call-reply bridge call-id ack-ok))
             (lambda (key . args)
               (format (current-error-port)
                       "Veilid app_call rejected: ~a ~a\n" key args)
               (force-output (current-error-port))
               (false-if-exception
                (bridge-app-call-reply bridge call-id (utf8->bv "err")))))))
        ((equal? kind "app_message")
         (let ((payload (cdr (assoc "payload" event))))
           (when payload
             (catch #t
               (lambda () (accept-frame (b64->bv payload)))
               (lambda (key . args)
                 (format (current-error-port)
                         "dropping Veilid frame: ~a ~a\n" key args)
                 (force-output (current-error-port)))))))
        ((equal? kind "route_change")
         (with-mutex route-mutex
           (hash-clear! routes))
         (when (dead-route-id? (cdr (assoc "dead_routes" event)) our-route-id)
           (rotate-our-route!)))))))

  (define (resolve-connect-target remote-peer)
    (let* ((hints (ocapn-peer-hints remote-peer))
           (dht-hint (and hints (hashmap-ref hints "dht" #f)))
           (route-hint (and hints (hashmap-ref hints "route" #f))))
      (cond
       (dht-hint
        (let* ((record-key (hint->dht-key dht-hint))
               (blob (resolve-dht-blob record-key)))
          (format (current-error-port)
                  "resolved DHT route for ~a (~a bytes)\n"
                  record-key (bytevector-length blob))
          (force-output (current-error-port))
          (status-set! 'dht-record record-key)
          (status-set! 'dht-status "resolved")
          (status-log! "route" "resolved DHT route")
          (values blob record-key)))
       (route-hint
        (values (hint->route-blob route-hint) #f))
       (else
        (error "sturdyref is missing a Veilid DHT or route hint" remote-peer)))))

  (methods
   [(netlayer-name) 'veilid]
   [(self-location? loc)
    (same-peer-location? location loc)]
   [(our-location) location]
   [(setup establisher)
    (set! conn-establisher establisher)]
   [(connect-to remote-peer)
    (unless (eq? (ocapn-peer-transport remote-peer) 'veilid)
      (error "Veilid netlayer cannot connect to" remote-peer))
    (call-with-values (lambda () (resolve-connect-target remote-peer))
      (lambda (remote-blob remote-dht-key)
        (let* ((remote-designator (ocapn-peer-designator remote-peer))
               (session (random-bytes 16)))
          (format (current-error-port) "connecting to ~a\n" remote-designator)
          (force-output (current-error-port))
          (let ((info (ensure-session session remote-designator remote-blob #f
                                      remote-dht-key)))
            (enqueue-frame remote-designator (caddr info)
                           (encode-hello session designator (current-route-blob)))
            ;; A second hello covers a peer that was still attaching.
            (call-with-new-thread
             (lambda ()
               (sleep 2)
               (when sender-alive
                 (enqueue-frame remote-designator (caddr info)
                                (encode-hello session designator
                                              (current-route-blob))))))
            (<- conn-establisher (car info) remote-peer)))))]
   [(reset-sessions)
    ;; Drop CapTP sessions so a later enliven reconnects and re-resolves DHT.
    (hash-for-each
     (lambda (key value)
       (when (pair? value)
         (<-np (car value) 'halt)))
     sessions)
    (hash-clear! sessions)
    (with-mutex route-mutex
      (hash-clear! routes))]
   [(reset-sessions-for remote-designator)
    ;; Drop only the sessions for one remote peer so other folders stay live.
    (halt-sessions-for remote-designator)
    (forget-route remote-designator)]
   [(halt)
    (set! sender-alive #f)
    (signal-condition-variable send-cv)
    (hash-for-each
     (lambda (key value)
       (when (pair? value)
         (<-np (car value) 'halt)))
     sessions)]))
