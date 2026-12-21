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
       (else (loop (1+ i)))))))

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
(status-reset!)

(let ((runner (test-runner-current)))
  (test-end "ui")
  (exit (if (zero? (test-runner-fail-count runner)) 0 1)))
