;;; Live peer status for the local dashboard.
;;;
;;; The HTTP UI reads a snapshot of this table. Peer, sync, and netlayer
;;; code update it as Veilid, DHT, and folder events happen.
;;; Single-folder share/join keep the original top-level fields. Multi-folder
;;; peers also publish a `folders` array with per-folder sturdyrefs, files,
;;; and activity.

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
            status-upsert-folder!
            status-set-folder!
            status-get-folder
            status-set-bridge!
            status-refresh-veilid!
            status-snapshot
            conflict-file?))

(define activity-limit 80)
(define mutex (make-mutex))
(define table (make-hash-table))
(define folders (make-hash-table))
(define folder-order '())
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
    (set! folders (make-hash-table))
    (set! folder-order '())
    (set! ready? #f)))

(define (empty-folder-table)
  (let ((entry (make-hash-table)))
    (hash-set! entry 'activity '())
    entry))

(define (status-init! alist)
  (with-mutex mutex
    (set! table (make-hash-table))
    (set! folders (make-hash-table))
    (set! folder-order '())
    (hash-set! table 'activity '())
    (hash-set! table 'attached #f)
    (hash-set! table 'public-internet-ready #f)
    (hash-set! table 'route-ready #f)
    (hash-set! table 'dht-published #f)
    (for-each (lambda (pair)
                (hash-set! table (car pair) (cdr pair)))
              alist)
    (set! ready? #t))
  ;; Mirror a classic share/join peer as a single folder so the dashboard
  ;; can always read `folders` without changing the top-level contract.
  (let ((folder (status-get 'folder))
        (mode (status-get 'mode)))
    (when (and (string? folder) (string? mode) (not (string=? mode "multi")))
      (status-upsert-folder!
       "default"
       `((id . "default")
         (name . ,(basename folder))
         (mode . ,mode)
         (path . ,folder)
         (access . ,(or (status-get 'access) "read-write")))))))

(define (status-set! key value)
  (when ready?
    (with-mutex mutex
      (hash-set! table key value)
      (when (and (= (length folder-order) 1)
                 (member key '(sturdyref-ro sturdyref-rw sturdyref-connected
                               access folder)))
        (let ((entry (hash-ref folders (car folder-order))))
          (when entry
            (hash-set! entry (if (eq? key 'folder) 'path key) value)))))))

(define (status-get key)
  (with-mutex mutex
    (hash-ref table key)))

(define (trim-activity events)
  (if (> (length events) activity-limit)
      (list-head events activity-limit)
      events))

(define* (status-log! kind message #:optional folder-id)
  (when ready?
    (with-mutex mutex
      (let* ((event `(("time" . ,(current-time))
                      ("kind" . ,kind)
                      ("message" . ,message)
                      ("folder" . ,(or folder-id 'null))))
             (prev (or (hash-ref table 'activity) '()))
             (next (cons event prev)))
        (hash-set! table 'activity (trim-activity next))
        (when folder-id
          (let ((entry (hash-ref folders folder-id)))
            (when entry
              (let* ((folder-prev (or (hash-ref entry 'activity) '()))
                     (folder-next (cons event folder-prev)))
                (hash-set! entry 'activity (trim-activity folder-next))))))))))

(define (status-upsert-folder! id alist)
  (when ready?
    (with-mutex mutex
      (let ((entry (or (hash-ref folders id) (empty-folder-table))))
        (for-each (lambda (pair)
                    (hash-set! entry (car pair) (cdr pair)))
                  alist)
        (hash-set! folders id entry)
        (unless (member id folder-order)
          (set! folder-order (append folder-order (list id))))))))

(define (status-set-folder! id key value)
  (when ready?
    (with-mutex mutex
      (let ((entry (hash-ref folders id)))
        (when entry
          (hash-set! entry key value)
          ;; Keep the classic top-level fields in sync for a one-folder peer.
          (when (and (= (length folder-order) 1)
                     (member key '(sturdyref-ro sturdyref-rw sturdyref-connected
                                   access path)))
            (cond
             ((eq? key 'path) (hash-set! table 'folder value))
             (else (hash-set! table key value)))))))))

(define (status-get-folder id key)
  (with-mutex mutex
    (let ((entry (hash-ref folders id)))
      (and entry (hash-ref entry key)))))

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

(define (folder-snapshot id)
  (let ((entry (hash-ref folders id)))
    (if (not entry)
        #f
        (let ((path (hash-ref entry 'path)))
          `(("id" . ,(string-or-null (or (hash-ref entry 'id) id)))
            ("name" . ,(string-or-null (or (hash-ref entry 'name) id)))
            ("mode" . ,(string-or-null (hash-ref entry 'mode)))
            ("path" . ,(string-or-null path))
            ("access" . ,(string-or-null (hash-ref entry 'access)))
            ("sturdyrefs" .
             (("read_only" . ,(string-or-null (hash-ref entry 'sturdyref-ro)))
              ("read_write" . ,(string-or-null (hash-ref entry 'sturdyref-rw)))
              ("connected" . ,(string-or-null (hash-ref entry 'sturdyref-connected)))
              ("access_mode" . ,(string-or-null (hash-ref entry 'access)))))
            ("files" . ,(scan-status-files path))
            ("activity" . ,(list->vector (or (hash-ref entry 'activity) '()))))))))

(define (status-snapshot)
  "Return an alist suitable for JSON encoding."
  (status-refresh-veilid!)
  (let ((folder (status-get 'folder)))
    (with-mutex mutex
      (let* ((activity (or (hash-ref table 'activity) '()))
             (folder-snaps (filter-map folder-snapshot folder-order))
             (primary (and (pair? folder-snaps) (car folder-snaps)))
             (files (if (and primary (> (length folder-snaps) 1))
                        (alist-ref* primary "files")
                        (scan-status-files folder))))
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
          ("files" . ,files)
          ("folders" . ,(list->vector folder-snaps))
          ("activity" . ,(list->vector activity))
          ("ui" .
           (("host" . ,(or (hash-ref table 'ui-host) "127.0.0.1"))
            ("port" . ,(or (hash-ref table 'ui-port) 'null)))))))))
