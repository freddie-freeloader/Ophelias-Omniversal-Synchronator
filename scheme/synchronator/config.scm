;;; Declarative multi-folder peer configuration.
;;;
;;; A config file is JSON. Top-level keys describe the shared peer
;;; (state directory, optional UI, poll interval). Each folder entry
;;; is either a local share or a join against a remote sturdyref.

(define-module (synchronator config)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (synchronator fs)
  #:use-module (synchronator json)
  #:export (load-config
            parse-config
            config-ref
            config-state
            config-ui-bind
            config-ui-port
            config-poll-interval
            config-folders
            config-has-share?
            config-has-join?
            folder-ref
            folder-id
            folder-name
            folder-path
            folder-mode
            folder-sturdyref
            folder-access
            folder-share?
            folder-join?
            expand-config-path
            valid-folder-id?))

(define default-poll-interval 1)
(define default-ui-bind "127.0.0.1")
(define loopback-binds '("127.0.0.1" "localhost" "::1"))

(define (alist-ref* alist key)
  (and (list? alist)
       (let ((pair (assoc key alist)))
         (and pair (cdr pair)))))

(define (json-null? value)
  (or (not value) (eq? value 'null)))

(define (config-error message . args)
  (apply error (string-append "invalid config: " message) args))

(define (config-ref config key)
  (alist-ref* config key))

(define (config-state config) (config-ref config "state"))
(define (config-ui-bind config) (or (config-ref config "ui-bind") default-ui-bind))
(define (config-ui-port config)
  (let ((port (config-ref config "ui-port")))
    (and port (not (eq? port 'null)) port)))
(define (config-poll-interval config)
  (or (config-ref config "poll-interval") default-poll-interval))
(define (config-folders config) (or (config-ref config "folders") '()))

(define (folder-ref folder key) (alist-ref* folder key))
(define (folder-id folder) (folder-ref folder "id"))
(define (folder-name folder) (folder-ref folder "name"))
(define (folder-path folder) (folder-ref folder "path"))
(define (folder-mode folder) (folder-ref folder "mode"))
(define (folder-sturdyref folder)
  (let ((value (folder-ref folder "sturdyref")))
    (and value (not (eq? value 'null)) value)))
(define (folder-access folder) (or (folder-ref folder "access") "read-write"))
(define (folder-share? folder) (string=? (folder-mode folder) "share"))
(define (folder-join? folder) (string=? (folder-mode folder) "join"))

(define (config-has-share? config)
  (any folder-share? (config-folders config)))

(define (config-has-join? config)
  (any folder-join? (config-folders config)))

(define (valid-folder-id? id)
  (and (string? id)
       (not (string-null? id))
       (string-every
        (lambda (ch)
          (or (char-alphabetic? ch)
              (char-numeric? ch)
              (char=? ch #\-)
              (char=? ch #\_)
              (char=? ch #\.)))
        id)
       (not (string-prefix? "." id))))

(define (home-directory)
  (or (getenv "HOME") (config-error "HOME is not set")))

(define (expand-config-path path base-dir)
  (unless (and (string? path) (not (string-null? path)))
    (config-error "path must be a non-empty string" path))
  (let ((expanded
         (cond
          ((string=? path "~") (home-directory))
          ((string-prefix? "~/" path)
           (string-append (home-directory) (substring path 1)))
          ((string-prefix? "/" path) path)
          (else (string-append base-dir "/" path)))))
    (canonicalize-missing expanded)))

(define (canonicalize-missing path)
  ;; Avoid requiring the path to exist; collapse . and keep the rest.
  (let loop ((parts (string-split path #\/))
             (acc '()))
    (cond
     ((null? parts)
      (let ((cleaned (string-join (reverse acc) "/")))
        (if (string-prefix? "/" path)
            (string-append "/" cleaned)
            (if (string-null? cleaned) "." cleaned))))
     ((or (string=? (car parts) "") (string=? (car parts) "."))
      (loop (cdr parts) acc))
     ((string=? (car parts) "..")
      (loop (cdr parts) (if (null? acc) acc (cdr acc))))
     (else (loop (cdr parts) (cons (car parts) acc))))))

(define (require-string alist key context)
  (let ((value (alist-ref* alist key)))
    (unless (and (string? value) (not (string-null? value)))
      (config-error "~a requires a non-empty ~a" context key))
    value))

(define (optional-string alist key)
  (let ((value (alist-ref* alist key)))
    (cond
     ((json-null? value) #f)
     ((string? value) value)
     (else (config-error "~a must be a string" key value)))))

(define (parse-poll-interval value)
  (cond
   ((json-null? value) default-poll-interval)
   ((and (number? value) (integer? value) (> value 0)) value)
   ((and (string? value)
         (let ((n (string->number value)))
           (and n (integer? n) (> n 0) n))))
   (else (config-error "poll_interval must be a positive integer" value))))

(define (parse-ui-port value)
  (cond
   ((json-null? value) #f)
   ((and (number? value) (integer? value) (>= value 0) (<= value 65535)) value)
   ((and (string? value)
         (let ((n (string->number value)))
           (and n (integer? n) (>= n 0) (<= n 65535) n))))
   (else (config-error "ui port must be an integer from 0 to 65535" value))))

(define (parse-ui-bind value)
  (let ((bind (cond
               ((json-null? value) default-ui-bind)
               ((string? value) value)
               (else (config-error "ui bind must be a string" value)))))
    (unless (member bind loopback-binds)
      (config-error "status UI binds only to a loopback address" bind))
    (if (string=? bind "localhost") default-ui-bind bind)))

(define (parse-ui raw)
  (let ((ui (alist-ref* raw "ui"))
        (top-port (or (alist-ref* raw "ui_port")
                      (alist-ref* raw "ui-port"))))
    (cond
     ((and ui (not (list? ui)))
      (config-error "ui must be an object"))
     (ui
      (cons (parse-ui-bind (alist-ref* ui "bind"))
            (parse-ui-port (or (alist-ref* ui "port") top-port))))
     (else
      (cons default-ui-bind (parse-ui-port top-port))))))

(define (slugify name)
  (let* ((lower (string-downcase name))
         (chars (map (lambda (ch)
                       (if (or (char-alphabetic? ch)
                               (char-numeric? ch)
                               (char=? ch #\-)
                               (char=? ch #\_))
                           ch
                           #\-))
                     (string->list lower)))
         (slug (string-trim-both (list->string chars) #\-)))
    (if (string-null? slug) "folder" slug)))

(define (parse-access value mode)
  (let ((access (cond
                 ((json-null? value) "read-write")
                 ((string? value) value)
                 (else (config-error "access must be a string" value)))))
    (unless (or (string=? access "read-write")
                (string=? access "read-only"))
      (config-error "access must be read-only or read-write" access))
    (when (and (string=? mode "share")
               (not (string=? access "read-write")))
      (config-error "share folders always export read-write and read-only sturdyrefs"))
    access))

(define (parse-folder raw index base-dir seen-ids seen-paths)
  (unless (list? raw)
    (config-error "folders[~a] must be an object" index))
  (let* ((name (or (optional-string raw "name")
                   (optional-string raw "id")
                   (config-error "folders[~a] requires id or name" index)))
         (id (or (optional-string raw "id") (slugify name)))
         (path (expand-config-path (require-string raw "path" (string-append "folders[" (number->string index) "]"))
                                   base-dir))
         (mode (require-string raw "mode" (string-append "folders[" (number->string index) "]")))
         (sturdyref (optional-string raw "sturdyref"))
         (access (parse-access (or (alist-ref* raw "access")
                                   (alist-ref* raw "mode_access"))
                               mode)))
    (unless (valid-folder-id? id)
      (config-error "folder id must use letters, digits, '.', '_' or '-'" id))
    (unless (or (string=? mode "share") (string=? mode "join"))
      (config-error "folder mode must be share or join" mode))
    (when (hash-ref seen-ids id)
      (config-error "duplicate folder id" id))
    (when (hash-ref seen-paths path)
      (config-error "duplicate folder path" path))
    (hash-set! seen-ids id #t)
    (hash-set! seen-paths path #t)
    (cond
     ((string=? mode "join")
      (unless (and sturdyref (string-prefix? "ocapn://" sturdyref))
        (config-error "join folder ~a requires an ocapn sturdyref" id)))
     ((string=? mode "share")
      (when sturdyref
        (config-error "share folder ~a must not set sturdyref" id))))
    `(("id" . ,id)
      ("name" . ,name)
      ("path" . ,path)
      ("mode" . ,mode)
      ("sturdyref" . ,(or sturdyref 'null))
      ("access" . ,access))))

(define (vector->list* value)
  (cond
   ((vector? value) (vector->list value))
   ((list? value) value)
   (else #f)))

(define (parse-config raw base-dir)
  "Validate a decoded JSON object and return a normalized config alist."
  (unless (list? raw)
    (config-error "root must be a JSON object"))
  (let* ((state-raw (require-string raw "state" "config"))
         (state (expand-config-path state-raw base-dir))
         (ui (parse-ui raw))
         (poll (parse-poll-interval (or (alist-ref* raw "poll_interval")
                                        (alist-ref* raw "poll-interval"))))
         (folders-raw (vector->list* (alist-ref* raw "folders"))))
    (unless (and folders-raw (pair? folders-raw))
      (config-error "folders must be a non-empty array"))
    (let ((seen-ids (make-hash-table))
          (seen-paths (make-hash-table)))
      `(("state" . ,state)
        ("ui-bind" . ,(car ui))
        ("ui-port" . ,(or (cdr ui) 'null))
        ("poll-interval" . ,poll)
        ("folders" . ,(let loop ((rest folders-raw) (i 0) (acc '()))
                        (if (null? rest)
                            (reverse acc)
                            (loop (cdr rest)
                                  (1+ i)
                                  (cons (parse-folder (car rest) i base-dir
                                                      seen-ids seen-paths)
                                        acc)))))))))

(define (load-config path)
  "Read PATH, parse JSON, and return a validated config alist."
  (unless (file-exists? path)
    (config-error "config file not found" path))
  (let* ((abs (canonicalize-path path))
         (base-dir (dirname abs))
         (raw (json-decode (read-text-file abs))))
    (parse-config raw base-dir)))
