#!/usr/bin/env guile
!#
;;; Local status UI tests. These do not touch Veilid.

(add-to-load-path
 (string-append (dirname (current-filename)) "/../scheme"))

(use-modules (srfi srfi-64)
             (web client)
             (web response)
             (rnrs bytevectors)
             (synchronator fs)
             (synchronator json)
             (synchronator status)
             (synchronator ui))

(test-begin "ui")

(define root
  (canonicalize-path
   (string-append (dirname (current-filename)) "/..")))
(setenv "SYNCHRONATOR_ROOT" root)

(define folder "/tmp/oos-ui-unit")
(ensure-directory folder)
(write-text-file (string-append folder "/note.txt") "hello notes\n")
(write-text-file (string-append folder "/note.txt.sync-conflict-20261221-120000-peer")
                 "local copy\n")

(define (body->string body)
  (cond
   ((string? body) body)
   ((bytevector? body) (utf8->string body))
   (else "")))

(define (http-get-text url)
  (call-with-values (lambda () (http-get url #:decode-body? #f))
    (lambda (response body)
      (cons (response-code response) (body->string body)))))

(define (http-get-bytes url)
  (call-with-values (lambda () (http-get url #:decode-body? #f))
    (lambda (response body)
      (cons (response-code response) (body->string body)))))

(define (alist-ref* alist key)
  (let ((pair (assoc key alist)))
    (and pair (cdr pair))))

(status-init! `((mode . "share")
                (folder . ,folder)
                (access . "read-write")
                (attached . #t)
                (veilid-state . "AttachedGood")
                (public-internet-ready . #t)
                (route-ready . #t)
                (route-bytes . 128)
                (dht-record . "VLD0:share-record")
                (dht-published . #t)
                (dht-published-at . 1797680000)
                (dht-status . "published")
                (sturdyref-ro . "ocapn://share.veilid/s/ro?dht=abc")
                (sturdyref-rw . "ocapn://share.veilid/s/rw?dht=abc")))
(status-log! "share" "minted sturdyrefs")

(define port (start-ui-server! 0))
(define base (string-append "http://127.0.0.1:" (number->string port)))

(test-equal "UI binds to the loopback host"
  "127.0.0.1"
  ui-loopback-host)

(let ((page (http-get-text (string-append base "/"))))
  (test-equal "dashboard HTML is served" 200 (car page))
  (test-assert "dashboard loads the Elm bundle"
    (string-contains (cdr page) "/elm.js"))
  (test-assert "dashboard loads the Flowers stylesheet"
    (string-contains (cdr page) "/flowers.css")))

(let ((css (http-get-bytes (string-append base "/flowers.css"))))
  (test-equal "Flowers stylesheet is served" 200 (car css))
  (test-assert "Flowers stylesheet includes shared tokens"
    (string-contains (cdr css) "--color-paper")))

(let ((js (http-get-bytes (string-append base "/elm.js"))))
  (test-equal "Elm bundle is served" 200 (car js))
  (test-assert "Elm bundle contains the compiled app"
    (string-contains (cdr js) "Elm")))

(let* ((reply (http-get-text (string-append base "/api/status")))
       (payload (json-decode (cdr reply)))
       (veilid (alist-ref* payload "veilid"))
       (refs (alist-ref* payload "sturdyrefs"))
       (files (alist-ref* payload "files")))
  (test-equal "share status endpoint succeeds" 200 (car reply))
  (test-equal "share status reports sharing mode" "share" (alist-ref* payload "mode"))
  (test-equal "share status includes the DHT record"
    "VLD0:share-record"
    (alist-ref* veilid "dht_record"))
  (test-equal "share status includes the read-only sturdyref"
    "ocapn://share.veilid/s/ro?dht=abc"
    (alist-ref* refs "read_only"))
  (test-equal "share status includes the read-write sturdyref"
    "ocapn://share.veilid/s/rw?dht=abc"
    (alist-ref* refs "read_write"))
  (test-assert "share status lists synced files"
    (and (vector? files) (> (vector-length files) 0)))
  (test-assert "share status marks conflict files"
    (let loop ((i 0))
      (cond
       ((= i (vector-length files)) #f)
       ((eq? (alist-ref* (vector-ref files i) "conflict") #t) #t)
       (else (loop (1+ i))))))
  (let ((folders (alist-ref* payload "folders")))
    (test-assert "share status includes a folders array"
      (and (vector? folders) (= (vector-length folders) 1)))
    (test-equal "single-folder share status keeps the folder path"
      folder
      (alist-ref* (vector-ref folders 0) "path"))))

(stop-ui-server!)

(status-init! `((mode . "join")
                (folder . ,folder)
                (access . "read-only")
                (attached . #t)
                (veilid-state . "AttachedGood")
                (public-internet-ready . #t)
                (route-ready . #t)
                (route-bytes . 96)
                (dht-record . "VLD0:share-record")
                (dht-status . "resolved")
                (sturdyref-connected . "ocapn://share.veilid/s/ro?dht=abc")))
(status-log! "synced" "pull note.txt")

(define join-port (start-ui-server! 0))
(define join-base (string-append "http://127.0.0.1:" (number->string join-port)))

(let* ((reply (http-get-text (string-append join-base "/api/status")))
       (payload (json-decode (cdr reply)))
       (refs (alist-ref* payload "sturdyrefs"))
       (activity (alist-ref* payload "activity")))
  (test-equal "join status endpoint succeeds" 200 (car reply))
  (test-equal "join status reports joining mode" "join" (alist-ref* payload "mode"))
  (test-equal "join status reports read-only access" "read-only" (alist-ref* payload "access"))
  (test-equal "join status includes the connected sturdyref"
    "ocapn://share.veilid/s/ro?dht=abc"
    (alist-ref* refs "connected"))
  (test-equal "join status reports resolved DHT"
    "resolved"
    (alist-ref* (alist-ref* payload "veilid") "dht_status"))
  (test-assert "join status includes recent activity"
    (and (vector? activity) (> (vector-length activity) 0))))

(let ((missing (http-get-text (string-append join-base "/nope"))))
  (test-equal "unknown UI paths return 404" 404 (car missing)))

(stop-ui-server!)

(define notes-folder "/tmp/oos-ui-unit-notes")
(define inbox-folder "/tmp/oos-ui-unit-inbox")
(ensure-directory notes-folder)
(ensure-directory inbox-folder)
(write-text-file (string-append notes-folder "/note.txt") "shared notes\n")
(write-text-file (string-append inbox-folder "/inbox.txt") "joined inbox\n")

(status-reset!)
(status-init! `((mode . "multi")
                (folder . ,notes-folder)
                (access . "read-write")
                (attached . #t)
                (veilid-state . "AttachedGood")
                (public-internet-ready . #t)
                (route-ready . #t)
                (route-bytes . 128)
                (dht-record . "VLD0:multi-record")
                (dht-published . #t)
                (dht-status . "published")))
(status-upsert-folder! "notes"
                       `((id . "notes")
                         (name . "Notes")
                         (mode . "share")
                         (path . ,notes-folder)
                         (access . "read-write")))
(status-set-folder! "notes" 'sturdyref-ro "ocapn://multi.veilid/s/notes-ro?dht=abc")
(status-set-folder! "notes" 'sturdyref-rw "ocapn://multi.veilid/s/notes-rw?dht=abc")
(status-upsert-folder! "inbox"
                       `((id . "inbox")
                         (name . "Inbox")
                         (mode . "join")
                         (path . ,inbox-folder)
                         (access . "read-only")
                         (sturdyref-connected . "ocapn://remote.veilid/s/inbox?dht=def")))
(status-log! "share" "Notes: minted sturdyrefs" "notes")
(status-log! "synced" "Inbox: pull inbox.txt" "inbox")

(define multi-port (start-ui-server! 0))
(define multi-base (string-append "http://127.0.0.1:" (number->string multi-port)))

(let* ((reply (http-get-text (string-append multi-base "/api/status")))
       (payload (json-decode (cdr reply)))
       (folders (alist-ref* payload "folders"))
       (notes (and (vector? folders) (> (vector-length folders) 0) (vector-ref folders 0)))
       (inbox (and (vector? folders) (> (vector-length folders) 1) (vector-ref folders 1)))
       (notes-refs (and notes (alist-ref* notes "sturdyrefs")))
       (inbox-refs (and inbox (alist-ref* inbox "sturdyrefs")))
       (notes-files (and notes (alist-ref* notes "files")))
       (inbox-files (and inbox (alist-ref* inbox "files"))))
  (test-equal "multi-folder status endpoint succeeds" 200 (car reply))
  (test-equal "multi-folder status reports multi mode" "multi" (alist-ref* payload "mode"))
  (test-assert "multi-folder status lists both folders"
    (and (vector? folders) (= (vector-length folders) 2)))
  (test-equal "multi-folder status keeps the notes folder name" "Notes" (alist-ref* notes "name"))
  (test-equal "multi-folder status keeps the notes share mode" "share" (alist-ref* notes "mode"))
  (test-equal "multi-folder status includes the notes read-only sturdyref"
    "ocapn://multi.veilid/s/notes-ro?dht=abc"
    (alist-ref* notes-refs "read_only"))
  (test-equal "multi-folder status includes the notes read-write sturdyref"
    "ocapn://multi.veilid/s/notes-rw?dht=abc"
    (alist-ref* notes-refs "read_write"))
  (test-equal "multi-folder status keeps the inbox join mode" "join" (alist-ref* inbox "mode"))
  (test-equal "multi-folder status includes the inbox connected sturdyref"
    "ocapn://remote.veilid/s/inbox?dht=def"
    (alist-ref* inbox-refs "connected"))
  (test-assert "multi-folder status lists notes files"
    (and (vector? notes-files) (> (vector-length notes-files) 0)))
  (test-assert "multi-folder status lists inbox files"
    (and (vector? inbox-files) (> (vector-length inbox-files) 0)))
  (test-equal "multi-folder notes files stay isolated from inbox"
    "note.txt"
    (alist-ref* (vector-ref notes-files 0) "path"))
  (test-equal "multi-folder inbox files stay isolated from notes"
    "inbox.txt"
    (alist-ref* (vector-ref inbox-files 0) "path")))

(stop-ui-server!)
(status-reset!)

(let ((runner (test-runner-current)))
  (test-end "ui")
  (exit (if (zero? (test-runner-fail-count runner)) 0 1)))
