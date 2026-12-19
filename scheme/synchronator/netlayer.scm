;;; OCapN netlayer that carries CapTP over Veilid private routes.
;;;
;;; CapTP expects an ordered, reliable byte stream. Veilid app messages are
;;; datagrams of at most 32768 bytes, so this netlayer:
;;;   - frames and chunks CapTP payloads
;;;   - sends each frame with app_call and waits for an ack
;;;   - retries and re-imports a private route when Veilid loses it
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
  #:export (^veilid-netlayer
            make-veilid-designator
            route-blob->hint
            hint->route-blob))

(define (make-veilid-designator)
  (base32-encode (random-bytes 32)))

(define (route-blob->hint blob)
  (base64-encode blob #:alphabet base64-url-alphabet #:padding? #f))

(define (hint->route-blob hint)
  (base64-decode hint #:alphabet base64-url-alphabet #:padding? #f))

(define (our-peer designator route-blob)
  (make-ocapn-peer 'veilid designator
                   (hashmap ("route" (route-blob->hint route-blob)))))

(define ack-ok (utf8->bv "ok"))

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

(define* (^veilid-netlayer bcom bridge designator route-blob route-id vat)
  (define location (our-peer designator route-blob))
  (define sessions (make-hash-table))
  (define routes (make-hash-table))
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

  (define (enqueue-frame remote-designator remote-blob frame)
    (with-mutex send-mutex
      (set! send-queue
            (append send-queue
                    (list (list remote-designator remote-blob frame))))
      (signal-condition-variable send-cv)))

  (define (deliver-frame remote-designator remote-blob frame)
    (let loop ((attempt 1))
      (catch #t
        (lambda ()
          (let* ((remote-route (lookup-route remote-designator remote-blob))
                 (reply (bridge-app-call bridge remote-route frame))
                 (answer (b64->bv (cdr (assoc "reply" reply)))))
            (unless (bytevector=? answer ack-ok)
              (error "remote Veilid peer did not ack frame"))))
        (lambda (key . args)
          (forget-route remote-designator)
          (if (>= attempt 10)
              (begin
                (format (current-error-port)
                        "Veilid send failed after ~a attempts: ~a ~a\n"
                        attempt key args)
                (force-output (current-error-port)))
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

  (define (send-captp remote-designator remote-blob session bytes)
    (let* ((chunks (chunk-payload bytes))
           (count (length chunks))
           (msg-id next-msg-id))
      (set! next-msg-id (1+ next-msg-id))
      (let loop ((i 0) (rest chunks))
        (unless (null? rest)
          (enqueue-frame remote-designator remote-blob
                         (encode-frame frame-type-captp session msg-id i count (car rest)))
          (loop (1+ i) (cdr rest))))))

  (define (ensure-session session remote-designator remote-blob incoming?)
    (let ((key (session-key session)))
      (or (hash-ref sessions key)
          (let* ((io (spawn ^session-io
                            (lambda (bytes)
                              (send-captp remote-designator remote-blob session bytes))))
                 (remote-loc (make-ocapn-peer
                              'veilid remote-designator
                              (hashmap ("route" (route-blob->hint remote-blob))))))
            (lookup-route remote-designator remote-blob)
            (hash-set! sessions key
                       (list io remote-designator remote-blob remote-loc))
            (when incoming?
              (unless conn-establisher
                (error "incoming session before netlayer setup"))
              (<-np conn-establisher io remote-loc))
            (list io remote-designator remote-blob remote-loc)))))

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
                                          (not existing))))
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
           (hash-clear! routes)))))))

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
    (let* ((hints (ocapn-peer-hints remote-peer))
           (hint (and hints (hashmap-ref hints "route" #f))))
      (unless hint
        (error "sturdyref is missing a Veilid route hint" remote-peer))
      (let* ((remote-blob (hint->route-blob hint))
             (remote-designator (ocapn-peer-designator remote-peer))
             (session (random-bytes 16)))
        (format (current-error-port) "connecting to ~a\n" remote-designator)
        (force-output (current-error-port))
        (let ((info (ensure-session session remote-designator remote-blob #f)))
          (enqueue-frame remote-designator remote-blob
                         (encode-hello session designator route-blob))
          ;; A second hello covers a peer that was still attaching.
          (call-with-new-thread
           (lambda ()
             (sleep 2)
             (when sender-alive
               (enqueue-frame remote-designator remote-blob
                              (encode-hello session designator route-blob)))))
          (<- conn-establisher (car info) remote-peer))))]
   [(halt)
    (set! sender-alive #f)
    (signal-condition-variable send-cv)
    (hash-for-each
     (lambda (key value)
       (when (pair? value)
         (<-np (car value) 'halt)))
     sessions)]))
