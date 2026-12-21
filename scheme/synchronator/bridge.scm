;;; Client for the local veilid-bridge Unix socket.

(define-module (synchronator bridge)
  #:use-module (ice-9 binary-ports)
  #:use-module (ice-9 threads)
  #:use-module (rnrs bytevectors)
  #:use-module (synchronator json)
  #:use-module (goblins contrib base64)
  #:export (bridge-connect
            bridge-close
            bridge-request
            bridge-set-event-handler!
            bridge-wait-attached
            bridge-status
            bridge-new-route
            bridge-import-route
            bridge-app-message
            bridge-app-call
            bridge-app-call-reply
            bridge-dht-ensure
            bridge-dht-publish
            bridge-dht-get
            bv->b64
            b64->bv))

(define (bv->b64 bv)
  (base64-encode bv))

(define (b64->bv str)
  (base64-decode str))

(define (write-frame port value)
  (let* ((bytes (string->utf8 (json-encode value)))
         (len (bytevector-length bytes))
         (hdr (make-bytevector 4)))
    (bytevector-u8-set! hdr 0 (ash len -24))
    (bytevector-u8-set! hdr 1 (logand (ash len -16) #xff))
    (bytevector-u8-set! hdr 2 (logand (ash len -8) #xff))
    (bytevector-u8-set! hdr 3 (logand len #xff))
    (put-bytevector port hdr)
    (put-bytevector port bytes)
    (force-output port)))

(define (read-frame port)
  (let ((hdr (get-bytevector-n port 4)))
    (if (or (eof-object? hdr) (< (bytevector-length hdr) 4))
        #f
        (let* ((len (logior (ash (bytevector-u8-ref hdr 0) 24)
                            (ash (bytevector-u8-ref hdr 1) 16)
                            (ash (bytevector-u8-ref hdr 2) 8)
                            (bytevector-u8-ref hdr 3)))
               (body (get-bytevector-n port len)))
          (if (or (eof-object? body) (< (bytevector-length body) len))
              #f
              (json-decode (utf8->string body)))))))

(define (alist-ref* alist key)
  (let ((pair (assoc key alist)))
    (and pair (cdr pair))))

(define (bridge-connect socket-path)
  (let loop ((tries 0))
    (catch #t
      (lambda ()
        (let ((sock (socket PF_UNIX SOCK_STREAM 0)))
          (connect sock AF_UNIX socket-path)
          (let* ((pending (make-hash-table))
                 (mutex (make-mutex))
                 (handler (list #f))
                 (alive (list #t))
                 (event-cv (make-condition-variable))
                 (write-mutex (make-mutex))
                 (client (vector sock pending mutex handler alive event-cv write-mutex)))
            (let ((events (list '())))
              ;; Reader thread must stay free to deliver RPC replies.
              ;; Event handlers may call back into the bridge, so they
              ;; run on a separate worker.
              (call-with-new-thread
               (lambda ()
                 (let worker ()
                   (when (car alive)
                     (let ((msg #f))
                       (with-mutex mutex
                         (let wait ()
                           (cond
                            ((pair? (car events))
                             (set! msg (car (car events)))
                             (set-car! events (cdr (car events))))
                            ((car alive)
                             (wait-condition-variable (vector-ref client 5) mutex)
                             (wait)))))
                       (when msg
                         (let ((h (car handler)))
                           (if h
                               (catch #t
                                 (lambda () (h msg))
                                 (lambda (key . args)
                                   (format (current-error-port)
                                           "bridge event handler error: ~a ~a\n"
                                           key args)))
                               (begin
                                 (with-mutex mutex
                                   (set-car! events (cons msg (car events))))
                                 (usleep 50000)))))
                       (worker))))))
              (call-with-new-thread
               (lambda ()
                 (catch #t
                   (lambda ()
                     (let read-loop ()
                       (when (car alive)
                         (let ((msg (read-frame sock)))
                           (when msg
                             (cond
                              ((alist-ref* msg "event")
                               (with-mutex mutex
                                 (set-car! events (append (car events) (list msg)))
                                 (signal-condition-variable (vector-ref client 5))))
                              ((alist-ref* msg "id")
                               (let ((id (alist-ref* msg "id")))
                                 (with-mutex mutex
                                   (let ((box (hash-ref pending id)))
                                     (when box
                                       (set-car! box msg)
                                       (signal-condition-variable (cdr box)))))))
                              (else #t)))
                           (read-loop)))))
                   (lambda args
                     (set-car! alive #f)
                     (signal-condition-variable (vector-ref client 5)))))))
            client)))
      (lambda args
        (if (< tries 50)
            (begin
              (usleep 100000)
              (loop (1+ tries)))
            (error "could not connect to veilid-bridge" socket-path args))))))

(define (bridge-close client)
  (set-car! (vector-ref client 4) #f)
  (signal-condition-variable (vector-ref client 5))
  (false-if-exception (close-port (vector-ref client 0))))

(define (bridge-set-event-handler! client proc)
  (set-car! (vector-ref client 3) proc))

(define (bridge-request client op . fields)
  (let* ((id (1+ (random 1000000000)))
         (mutex (vector-ref client 2))
         (pending (vector-ref client 1))
         (box (cons #f (make-condition-variable))))
    (with-mutex mutex
      (hash-set! pending id box)
      (with-mutex (vector-ref client 6)
        (write-frame (vector-ref client 0)
                     (cons (cons "id" id)
                           (cons (cons "op" op) fields)))))
    (with-mutex mutex
      (let wait ()
        (unless (car box)
          (wait-condition-variable (cdr box) mutex)
          (wait)))
      (hash-remove! pending id))
    (let ((reply (car box)))
      (unless (eq? (alist-ref* reply "ok") #t)
        (error "veilid-bridge error" op (alist-ref* reply "error")))
      reply)))

(define (bridge-wait-attached client timeout-ms)
  (bridge-request client "wait_attached" (cons "timeout_ms" timeout-ms)))

(define (bridge-status client)
  (bridge-request client "status"))

(define (bridge-new-route client)
  (let ((reply (bridge-request client "new_route")))
    (values (alist-ref* reply "route_id")
            (b64->bv (alist-ref* reply "blob")))))

(define (bridge-import-route client blob)
  (alist-ref* (bridge-request client "import_route"
                              (cons "blob" (bv->b64 blob)))
              "route_id"))

(define (bridge-app-message client route-id payload)
  (bridge-request client "app_message"
                  (cons "route_id" route-id)
                  (cons "payload" (bv->b64 payload))))

(define (bridge-app-call client route-id payload)
  (bridge-request client "app_call"
                  (cons "route_id" route-id)
                  (cons "payload" (bv->b64 payload))))

(define (bridge-app-call-reply client call-id payload)
  (bridge-request client "app_call_reply"
                  (cons "call_id" call-id)
                  (cons "payload" (bv->b64 payload))))

(define* (bridge-dht-ensure client #:key record-key owner)
  "Create or reopen a DHT record. Returns (record-key . owner)."
  (let ((reply (apply bridge-request
                      client
                      "dht_ensure"
                      (append (if record-key (list (cons "record_key" record-key)) '())
                              (if owner (list (cons "owner" owner)) '())))))
    (cons (alist-ref* reply "record_key")
          (alist-ref* reply "owner"))))

(define (bridge-dht-publish client record-key owner blob)
  (bridge-request client "dht_publish"
                  (cons "record_key" record-key)
                  (cons "owner" owner)
                  (cons "blob" (bv->b64 blob))))

(define* (bridge-dht-get client record-key #:optional (force-refresh #t))
  (b64->bv (alist-ref* (bridge-request client "dht_get"
                                       (cons "record_key" record-key)
                                       (cons "force_refresh" force-refresh))
                       "blob")))
