;;; Localhost-only HTTP status dashboard.
;;;
;;; The server binds strictly to 127.0.0.1 so the page stays private to
;;; this machine. The Elm dashboard and Flowers stylesheet are served from
;;; ui/dist; live data comes from /api/status.

(define-module (synchronator ui)
  #:use-module (ice-9 binary-ports)
  #:use-module (ice-9 rdelim)
  #:use-module (ice-9 threads)
  #:use-module (rnrs bytevectors)
  #:use-module (synchronator fs)
  #:use-module (synchronator json)
  #:use-module (synchronator status)
  #:export (ui-loopback-host
            parse-ui-port
            start-ui-server!
            stop-ui-server!
            ui-server-port
            ui-dist-dir))

(define ui-loopback-host "127.0.0.1")

(define server-mutex (make-mutex))
(define listen-socket #f)
(define server-alive? #f)
(define bound-port #f)

(define (parse-ui-port value)
  (cond
   ((not value) #f)
   ((number? value) value)
   ((string? value)
    (let ((n (string->number value)))
      (unless (and n (integer? n) (>= n 0) (<= n 65535))
        (error "invalid --ui-port" value))
      n))
   (else (error "invalid --ui-port" value))))

(define (ui-server-port)
  bound-port)

(define (repo-root)
  (or (getenv "SYNCHRONATOR_ROOT")
      (let ((here (dirname (or (current-filename) "."))))
        (dirname (dirname here)))))

(define (ui-dist-dir)
  (string-append (repo-root) "/ui/dist"))

(define (dist-file name)
  (string-append (ui-dist-dir) "/" name))

(define (content-type-for name)
  (cond
   ((string-suffix? ".html" name) "text/html; charset=utf-8")
   ((string-suffix? ".css" name) "text/css; charset=utf-8")
   ((string-suffix? ".js" name) "application/javascript; charset=utf-8")
   (else "application/octet-stream")))

(define (read-dist-file name)
  (let ((path (dist-file name)))
    (unless (file-exists? path)
      (error "missing UI asset; run build-ui" path))
    (read-file-bytes path)))

(define (http-response status reason content-type body)
  (let* ((bytes (if (bytevector? body) body (string->utf8 body)))
         (header (string-append
                  "HTTP/1.1 " (number->string status) " " reason "\r\n"
                  "Content-Type: " content-type "\r\n"
                  "Content-Length: " (number->string (bytevector-length bytes)) "\r\n"
                  "Cache-Control: no-store\r\n"
                  "Connection: close\r\n"
                  "\r\n")))
    (values (string->utf8 header) bytes)))

(define (request-path line)
  (let* ((parts (string-split (string-trim-both line) #\space))
         (target (if (>= (length parts) 2) (cadr parts) "/"))
         (q (string-index target #\?)))
    (if q (substring target 0 q) target)))

(define (read-http-request port)
  (let ((line (read-line port)))
    (if (or (eof-object? line) (not (string? line)))
        #f
        (begin
          (let drain ()
            (let ((header (read-line port)))
              (unless (or (eof-object? header)
                          (not (string? header))
                          (string-null? (string-trim-both header)))
                (drain))))
          line))))

(define (serve-asset name)
  (catch #t
    (lambda ()
      (http-response 200 "OK" (content-type-for name) (read-dist-file name)))
    (lambda _
      (http-response 503 "Service Unavailable" "text/plain; charset=utf-8"
                     "UI assets are missing. Run: devenv shell -- build-ui\n"))))

(define (handle-request line)
  (let ((path (request-path line)))
    (cond
     ((or (string=? path "/") (string=? path "/index.html"))
      (serve-asset "index.html"))
     ((string=? path "/elm.js")
      (serve-asset "elm.js"))
     ((string=? path "/flowers.css")
      (serve-asset "flowers.css"))
     ((string=? path "/app.css")
      (serve-asset "app.css"))
     ((string=? path "/api/status")
      (http-response 200 "OK" "application/json; charset=utf-8"
                     (json-encode (status-snapshot))))
     (else
      (http-response 404 "Not Found" "text/plain; charset=utf-8" "not found\n")))))

(define (serve-client client)
  (catch #t
    (lambda ()
      (let ((line (read-http-request client)))
        (when line
          (call-with-values (lambda () (handle-request line))
            (lambda (header body)
              (put-bytevector client header)
              (put-bytevector client body)
              (force-output client))))))
    (lambda _ #f))
  (false-if-exception (close-port client)))

(define (accept-loop sock)
  (let loop ()
    (when server-alive?
      (catch #t
        (lambda ()
          (let ((client (accept sock)))
            (when (pair? client)
              (serve-client (car client)))))
        (lambda _ #f))
      (loop))))

(define (open-loopback-socket port)
  (let ((sock (socket PF_INET SOCK_STREAM 0)))
    (setsockopt sock SOL_SOCKET SO_REUSEADDR 1)
    (bind sock AF_INET (inet-pton AF_INET ui-loopback-host) port)
    (listen sock 16)
    sock))

(define (start-ui-server! port)
  "Bind the status UI to 127.0.0.1:PORT. PORT 0 picks a free port."
  (with-mutex server-mutex
    (when listen-socket
      (error "status UI is already running"))
    (let* ((sock (open-loopback-socket port))
           (actual (sockaddr:port (getsockname sock))))
      (set! listen-socket sock)
      (set! bound-port actual)
      (set! server-alive? #t)
      (status-set! 'ui-host ui-loopback-host)
      (status-set! 'ui-port actual)
      (call-with-new-thread (lambda () (accept-loop sock)))
      (format #t "status UI: http://~a:~a\n" ui-loopback-host actual)
      (force-output)
      actual)))

(define (stop-ui-server!)
  (with-mutex server-mutex
    (set! server-alive? #f)
    (when listen-socket
      (false-if-exception (close-port listen-socket))
      (set! listen-socket #f)
      (set! bound-port #f))))
