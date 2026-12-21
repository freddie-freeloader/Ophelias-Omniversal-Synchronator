;;; Live peer status for the local dashboard.
;;;
;;; The HTTP UI reads a snapshot of this table. Peer, sync, and netlayer
;;; code update it as Veilid, DHT, and folder events happen.

(define-module (synchronator status)
  #:use-module (ice-9 threads)
  #:use-module (srfi srfi-1)
  #:use-module (synchronator bridge)
  #:use-module (synchronator fs)
  #:export (status-reset!
            status-init!
            status-ready?
            status-set!
            status-get
            status-log!
            status-set-bridge!
            status-refresh-veilid!
            status-snapshot
            conflict-file?))

(define activity-limit 80)
(define mutex (make-mutex))
(define table (make-hash-table))
(define ready? #f)

(define (conflict-file? path)
  (and (string? path)
       (string-contains path ".sync-conflict-")
       #t))

(define (status-ready?)
  ready?)

(define (status-reset!)
  (with-mutex mutex
    (set! table (make-hash-table))
    (set! ready? #f)))

(define (status-init! alist)
  (with-mutex mutex
    (set! table (make-hash-table))
    (hash-set! table 'activity '())
    (hash-set! table 'attached #f)
    (hash-set! table 'public-internet-ready #f)
    (hash-set! table 'route-ready #f)
    (hash-set! table 'dht-published #f)
    (for-each (lambda (pair)
                (hash-set! table (car pair) (cdr pair)))
              alist)
    (set! ready? #t)))

(define (status-set! key value)
  (when ready?
    (with-mutex mutex
      (hash-set! table key value))))

(define (status-get key)
  (with-mutex mutex
    (hash-ref table key)))

(define (status-log! kind message)
  (when ready?
    (with-mutex mutex
      (let* ((event `(("time" . ,(current-time))
                      ("kind" . ,kind)
                      ("message" . ,message)))
             (prev (or (hash-ref table 'activity) '()))
             (next (cons event prev)))
        (hash-set! table 'activity
                   (if (> (length next) activity-limit)
                       (list-head next activity-limit)
                       next))))))

(define (status-set-bridge! bridge)
  (status-set! 'bridge bridge))

(define (alist-ref* alist key)
  (and (list? alist)
       (let ((pair (assoc key alist)))
         (and pair (cdr pair)))))

(define (status-refresh-veilid!)
  (let ((bridge (status-get 'bridge)))
    (when bridge
      (catch #t
        (lambda ()
          (let* ((reply (bridge-status bridge))
                 (attachment (alist-ref* reply "attachment")))
            (when attachment
              (status-set! 'veilid-state (alist-ref* attachment "state"))
              (status-set! 'public-internet-ready
                           (eq? (alist-ref* attachment "public_internet_ready") #t))
              (status-set! 'attached #t))))
        (lambda _ #f)))))

(define (file-entry->alist entry)
  (let ((path (alist-ref* entry "path")))
    `(("path" . ,path)
      ("size" . ,(alist-ref* entry "size"))
      ("mtime" . ,(alist-ref* entry "mtime"))
      ("sha256" . ,(alist-ref* entry "sha256"))
      ("conflict" . ,(conflict-file? path)))))

(define (scan-status-files folder)
  (if (and (string? folder) (file-exists? folder))
      (list->vector (map file-entry->alist (scan-folder folder)))
      #()))

(define (string-or-null value)
  (if (and value (not (eq? value 'null)))
      (if (symbol? value) (symbol->string value) value)
      'null))

(define (status-snapshot)
  "Return an alist suitable for JSON encoding."
  (status-refresh-veilid!)
  (let ((folder (status-get 'folder)))
    (with-mutex mutex
      (let ((activity (or (hash-ref table 'activity) '())))
        `(("mode" . ,(string-or-null (hash-ref table 'mode)))
          ("folder" . ,(string-or-null folder))
          ("access" . ,(string-or-null (hash-ref table 'access)))
          ("veilid" .
           (("attached" . ,(eq? (hash-ref table 'attached) #t))
            ("state" . ,(string-or-null (hash-ref table 'veilid-state)))
            ("public_internet_ready" . ,(eq? (hash-ref table 'public-internet-ready) #t))
            ("route_ready" . ,(eq? (hash-ref table 'route-ready) #t))
            ("route_bytes" . ,(or (hash-ref table 'route-bytes) 0))
            ("dht_record" . ,(string-or-null (hash-ref table 'dht-record)))
            ("dht_published" . ,(eq? (hash-ref table 'dht-published) #t))
            ("dht_published_at" . ,(or (hash-ref table 'dht-published-at) 'null))
            ("dht_status" . ,(string-or-null (or (hash-ref table 'dht-status) "idle")))))
          ("sturdyrefs" .
           (("read_only" . ,(string-or-null (hash-ref table 'sturdyref-ro)))
            ("read_write" . ,(string-or-null (hash-ref table 'sturdyref-rw)))
            ("connected" . ,(string-or-null (hash-ref table 'sturdyref-connected)))
            ("access_mode" . ,(string-or-null (hash-ref table 'access)))))
          ("files" . ,(scan-status-files folder))
          ("activity" . ,(list->vector activity))
          ("ui" .
           (("host" . ,(or (hash-ref table 'ui-host) "127.0.0.1"))
            ("port" . ,(or (hash-ref table 'ui-port) 'null)))))))))
