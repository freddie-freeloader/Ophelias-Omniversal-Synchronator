;;; Persistent peer identity for DHT-backed sturdyrefs.
;;;
;;; --state holds the Goblins designator, the Veilid DHT record key and
;;; owner keypair, and the minted read-only / read-write swiss numbers so
;;; the same sturdyrefs remain valid after a process restart.

(define-module (synchronator identity)
  #:use-module (goblins ocapn ids)
  #:use-module (goblins utils hashmap)
  #:use-module (synchronator fs)
  #:use-module (synchronator netlayer)
  #:export (load-or-create-designator
            load-dht-identity
            save-dht-identity
            load-sturdyrefs
            save-sturdyrefs
            folder-identity-dir
            load-folder-sturdyrefs
            save-folder-sturdyrefs
            sturdyref-swiss
            sturdyref-dht-hint
            make-persisted-sturdyref))

(define (state-path state-dir name)
  (join-path state-dir name))

(define (read-optional path)
  (and (file-exists? path)
       (let ((text (string-trim-both (read-text-file path))))
         (and (not (string-null? text)) text))))

(define (load-or-create-designator state-dir)
  (let ((path (state-path state-dir "designator")))
    (or (read-optional path)
        (let ((designator (make-veilid-designator)))
          (write-text-file path designator)
          designator))))

(define (load-dht-identity state-dir)
  (let ((record (read-optional (state-path state-dir "dht-record")))
        (owner (read-optional (state-path state-dir "dht-owner"))))
    (and record owner (cons record owner))))

(define (save-dht-identity state-dir record-key owner)
  (write-text-file (state-path state-dir "dht-record") record-key)
  (write-text-file (state-path state-dir "dht-owner") owner))

(define (load-sturdyrefs state-dir)
  (let ((ro (read-optional (state-path state-dir "sturdyref-ro")))
        (rw (read-optional (state-path state-dir "sturdyref-rw"))))
    (and ro rw (cons ro rw))))

(define (save-sturdyrefs state-dir ro-ref rw-ref)
  (write-text-file (state-path state-dir "sturdyref-ro") ro-ref)
  (write-text-file (state-path state-dir "sturdyref-rw") rw-ref))

(define (folder-identity-dir state-dir folder-id)
  "Per-folder state under STATE-DIR/folders/FOLDER-ID."
  (join-path (join-path state-dir "folders") folder-id))

(define (load-folder-sturdyrefs state-dir folder-id)
  (let ((dir (folder-identity-dir state-dir folder-id)))
    (and (file-exists? dir)
         (load-sturdyrefs dir))))

(define (save-folder-sturdyrefs state-dir folder-id ro-ref rw-ref)
  (let ((dir (folder-identity-dir state-dir folder-id)))
    (ensure-directory-tree dir)
    (save-sturdyrefs dir ro-ref rw-ref)))

(define (sturdyref-swiss sturdyref-string)
  (ocapn-sturdyref-swiss-num (string->ocapn-id sturdyref-string)))

(define (sturdyref-dht-hint sturdyref-string)
  (let* ((id (string->ocapn-id sturdyref-string))
         (peer (ocapn-sturdyref-peer id))
         (hints (ocapn-peer-hints peer)))
    (and hints (hashmap-ref hints "dht" #f))))

(define (make-persisted-sturdyref peer-loc swiss)
  (ocapn-id->string (make-ocapn-sturdyref peer-loc swiss)))
