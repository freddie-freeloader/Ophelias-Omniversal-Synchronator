;;; Capability-based folder host and joining client.

(define-module (synchronator sync)
  #:use-module (srfi srfi-1)
  #:use-module (goblins)
  #:use-module (goblins actor-lib methods)
  #:use-module (goblins vat)
  #:use-module (goblins actor-lib on)
  #:use-module (synchronator fs)
  #:use-module (synchronator status)
  #:export (^folder-host
            read-only-facet
            sync-once
            load-index
            save-index
            remote-call
            folder-index-dir))

(define (alist-ref* alist key)
  (let ((pair (assoc key alist)))
    (and pair (cdr pair))))

(define (manifest-map entries)
  (fold (lambda (entry table)
          (hash-set! table (alist-ref* entry "path") entry)
          table)
        (make-hash-table)
        entries))

(define* (^folder-host bcom folder #:optional folder-id folder-label)
  (ensure-directory folder)
  (define (note kind verb path)
    (let ((prefix (if folder-label (string-append folder-label ": ") "")))
      (status-log! kind (string-append prefix verb " " path) folder-id)))
  (methods
   [(access) 'read-write]
   [(manifest) (scan-folder folder)]
   [(read-file path)
    (unless (safe-relative-path? path)
      (error "refusing unsafe path" path))
    (read-file-bytes (join-path folder path))]
   [(write-file path bytes)
    (unless (safe-relative-path? path)
      (error "refusing unsafe path" path))
    (write-file-bytes (join-path folder path) bytes)
    (note "updated" "updated" path)
    'ok]
   [(delete-file path)
    (unless (safe-relative-path? path)
      (error "refusing unsafe path" path))
    (delete-file-path (join-path folder path))
    (note "deleted" "deleted" path)
    'ok]))

(define (^read-only-folder bcom host)
  ;; A facet that forwards `access` would leak the host's read-write answer.
  ;; This wrapper is the capability boundary: pulls are allowed, writes are not.
  (methods
   [(access) 'read]
   [(manifest) ($ host 'manifest)]
   [(read-file path) ($ host 'read-file path)]
   [(write-file path bytes)
    (status-log! "rejected" (string-append "read-only write rejected: " path))
    (error "read-only capability: write-file denied")]
   [(delete-file path)
    (status-log! "rejected" (string-append "read-only delete rejected: " path))
    (error "read-only capability: delete-file denied")]))

(define (read-only-facet host)
  (spawn ^read-only-folder host))

(define (index-path state-dir)
  (join-path state-dir "sync-index.scm"))

(define (folder-index-dir state-dir folder-id)
  (join-path (join-path state-dir "folders") folder-id))

(define (load-index state-dir)
  (let ((path (index-path state-dir)))
    (if (file-exists? path)
        (call-with-input-file path read)
        '())))

(define (save-index state-dir index)
  (call-with-output-file (index-path state-dir)
    (lambda (port)
      (write index port)
      (newline port))))

(define (index-hash index path)
  (alist-ref* index path))

(define (index-set index path hash)
  (cons (cons path hash)
        (filter (lambda (pair) (not (equal? (car pair) path))) index)))

(define (index-remove index path)
  (filter (lambda (pair) (not (equal? (car pair) path))) index))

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
          (error "timed out waiting for remote call"))
        (usleep 50000)
        (loop (- left 0.05)))
       ((and (pair? (car box)) (eq? (caar box) 'error))
        (throw 'remote-error (cdar box)))
       (else (car box))))))

(define (remote-call vat remote . args)
  (wait-vow vat
            (with-vat vat
              (apply <- remote args))
            60))

(define (local-entry folder path)
  (let ((abs (join-path folder path)))
    (and (file-exists? abs)
         (eq? (stat:type (stat abs)) 'regular)
         (let ((bv (read-file-bytes abs)))
           `(("path" . ,path)
             ("sha256" . ,(file-sha256 bv))
             ("bytes" . ,bv))))))

(define (all-paths local-map remote-map index)
  (let ((table (make-hash-table)))
    (hash-for-each (lambda (k v) (hash-set! table k #t)) local-map)
    (hash-for-each (lambda (k v) (hash-set! table k #t)) remote-map)
    (for-each (lambda (pair) (hash-set! table (car pair) #t)) index)
    (hash-map->list (lambda (k v) k) table)))

(define (pull-file vat remote folder path)
  (let ((bytes (remote-call vat remote 'read-file path)))
    (write-file-bytes (join-path folder path) bytes)
    (file-sha256 bytes)))

(define (push-file vat remote folder path)
  (let ((bv (read-file-bytes (join-path folder path))))
    (remote-call vat remote 'write-file path bv)
    (file-sha256 bv)))

(define (save-conflict folder path peer)
  (let* ((abs (join-path folder path))
         (conflict (conflict-name path peer)))
    (when (file-exists? abs)
      (rename-file abs (join-path folder conflict)))
    conflict))

(define* (sync-once vat remote folder state-dir
                    #:key (peer-label "peer") (log-port (current-output-port))
                    folder-id folder-label)
  "Reconcile FOLDER with REMOTE. Returns an updated index alist."
  (ensure-directory folder)
  (ensure-directory-tree state-dir)
  (let* ((access (remote-call vat remote 'access))
         (writable? (eq? access 'read-write))
         (remote-entries (remote-call vat remote 'manifest))
         (local-entries (scan-folder folder))
         (remote-map (manifest-map remote-entries))
         (local-map (manifest-map local-entries))
         (index (load-index state-dir)))
    (define (log kind . args)
      (apply format log-port args)
      (force-output log-port)
      (let* ((message (string-trim-both (apply format #f args)))
             (tagged (if folder-label
                         (string-append folder-label ": " message)
                         message)))
        (status-log! kind tagged folder-id)))
    (for-each
     (lambda (path)
       (let* ((local (hash-ref local-map path))
              (remote-entry (hash-ref remote-map path))
              (local-hash (and local (alist-ref* local "sha256")))
              (remote-hash (and remote-entry (alist-ref* remote-entry "sha256")))
              (base (index-hash index path))
              (local-changed? (not (equal? local-hash base)))
              (remote-changed? (not (equal? remote-hash base))))
         (cond
          ((equal? local-hash remote-hash)
           (set! index (if local-hash
                           (index-set index path local-hash)
                           (index-remove index path))))

          ;; First sight of a path: no shared base yet.
          ((and (not base) remote-hash (not local-hash))
           (log "synced" "pull ~a\n" path)
           (let ((hash (pull-file vat remote folder path)))
             (set! index (index-set index path hash))))

          ((and (not base) local-hash (not remote-hash) writable?)
           (log "updated" "push new ~a\n" path)
           (let ((hash (push-file vat remote folder path)))
             (set! index (index-set index path hash))))

          ((and (not base) local-hash remote-hash)
           (let ((conflict (save-conflict folder path peer-label)))
             (log "conflict" "conflict on ~a; saved ~a\n" path conflict)
             (let ((hash (pull-file vat remote folder path)))
               (set! index (index-set index path hash)))))

          ((and (not remote-hash) local-hash (not local-changed?))
           (log "deleted" "delete local ~a\n" path)
           (delete-file-path (join-path folder path))
           (set! index (index-remove index path)))

          ((and (not local-hash) remote-hash (not remote-changed?) writable?)
           (log "deleted" "delete remote ~a\n" path)
           (remote-call vat remote 'delete-file path)
           (set! index (index-remove index path)))

          ((and (not local-hash) remote-hash remote-changed?)
           (log "synced" "restore remotely changed ~a after local delete\n" path)
           (let ((hash (pull-file vat remote folder path)))
             (set! index (index-set index path hash))))

          ((and local-hash (not remote-hash) local-changed? writable?)
           (log "updated" "push new ~a\n" path)
           (let ((hash (push-file vat remote folder path)))
             (set! index (index-set index path hash))))

          ((and local-hash (not remote-hash) (not writable?))
           (log "kept" "read-only peer keeping local-only ~a\n" path))

          ((and remote-hash (not local-changed?))
           (log "synced" "pull ~a\n" path)
           (let ((hash (pull-file vat remote folder path)))
             (set! index (index-set index path hash))))

          ((and local-hash local-changed? (not remote-changed?) writable?)
           (log "updated" "push ~a\n" path)
           (let ((hash (push-file vat remote folder path)))
             (set! index (index-set index path hash))))

          ((and local-hash local-changed? (not remote-changed?) (not writable?))
           (log "kept" "read-only peer keeping local edit of ~a\n" path))

          ((and local-hash remote-hash local-changed? remote-changed?)
           (let ((conflict (save-conflict folder path peer-label)))
             (log "conflict" "conflict on ~a; saved ~a\n" path conflict)
             (let ((hash (pull-file vat remote folder path)))
               (set! index (index-set index path hash)))))

          (else
           (log "note" "unhandled sync state for ~a\n" path)))))
     (all-paths local-map remote-map index))
    (save-index state-dir index)
    index))
