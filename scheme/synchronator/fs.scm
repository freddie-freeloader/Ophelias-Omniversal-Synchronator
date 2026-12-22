;;; Local folder scanning and file IO for the Synchronator.

(define-module (synchronator fs)
  #:use-module (ice-9 ftw)
  #:use-module (ice-9 binary-ports)
  #:use-module (ice-9 textual-ports)
  #:use-module (rnrs bytevectors)
  #:use-module (srfi srfi-1)
  #:use-module (goblins utils crypto)
  #:use-module (synchronator bytes)
  #:export (ensure-directory
            ensure-directory-tree
            scan-folder
            read-file-bytes
            write-file-bytes
            delete-file-path
            file-sha256
            conflict-name
            ignored-name?
            join-path
            safe-relative-path?
            write-text-file
            read-text-file))

(define (ensure-directory path)
  (unless (file-exists? path)
    (mkdir path)))

(define (ensure-directory-tree path)
  "Create PATH and any missing parents."
  (unless (or (string-null? path)
              (string=? path ".")
              (string=? path "/")
              (file-exists? path))
    (let ((parent (dirname path)))
      (unless (or (string=? parent path) (string=? parent "."))
        (ensure-directory-tree parent)))
    (unless (file-exists? path)
      (mkdir path))))

(define (join-path a b)
  (string-append a "/" b))

(define (ignored-name? name)
  (or (string=? name ".")
      (string=? name "..")
      (string=? name ".synchronator")
      (string-prefix? ".synchronator-" name)))

(define (safe-relative-path? path)
  (and (string? path)
       (not (string-null? path))
       (not (string-prefix? "/" path))
       (not (string-contains path ".."))
       (not (string-contains path "\\"))))

(define (file-sha256 bv)
  (hex-encode (sha256 bv)))

(define (read-file-bytes path)
  (call-with-input-file path get-bytevector-all #:binary #t))

(define (write-file-bytes path bv)
  (let ((dir (dirname path)))
    (unless (or (string=? dir ".") (file-exists? dir))
      (ensure-directory dir)))
  (let ((tmp (string-append path ".synchronator-tmp")))
    (call-with-output-file tmp
      (lambda (port)
        (put-bytevector port bv))
      #:binary #t)
    (rename-file tmp path)))

(define (delete-file-path path)
  (when (file-exists? path)
    (delete-file path)))

(define (conflict-name path peer)
  (let* ((stamp (strftime "%Y%m%d-%H%M%S" (localtime (current-time))))
         (dir (dirname path))
         (base (basename path))
         (name (string-append base ".sync-conflict-" stamp "-" peer)))
    (if (string=? dir ".")
        name
        (string-append dir "/" name))))

(define (scan-folder root)
  (define entries '())
  (define (walk rel)
    (let ((abs (if (string=? rel "") root (join-path root rel))))
      (when (file-exists? abs)
        (for-each
         (lambda (name)
           (unless (ignored-name? name)
             (let* ((child-rel (if (string=? rel "") name (join-path rel name)))
                    (child-abs (join-path root child-rel)))
               (cond
                ((and (file-exists? child-abs)
                      (eq? (stat:type (stat child-abs)) 'directory))
                 (walk child-rel))
                ((and (file-exists? child-abs)
                      (eq? (stat:type (stat child-abs)) 'regular))
                 (let* ((bv (read-file-bytes child-abs))
                        (st (stat child-abs)))
                   (set! entries
                         (cons `(("path" . ,child-rel)
                                 ("size" . ,(bytevector-length bv))
                                 ("mtime" . ,(stat:mtime st))
                                 ("sha256" . ,(file-sha256 bv)))
                               entries))))))))
         (or (scandir abs) '())))))
  (walk "")
  (sort entries (lambda (a b)
                  (string<? (cdr (assoc "path" a))
                            (cdr (assoc "path" b))))))

(define (write-text-file path text)
  (call-with-output-file path
    (lambda (port) (display text port))))

(define (read-text-file path)
  (call-with-input-file path get-string-all))
