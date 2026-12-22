#!/usr/bin/env guile
!#
;;; Config parsing, validation, and per-folder sturdyref persistence.
;;; These tests do not touch Veilid.

(add-to-load-path
 (string-append (dirname (current-filename)) "/../scheme"))

(use-modules (srfi srfi-64)
             (rnrs bytevectors)
             (goblins ocapn ids)
             (goblins utils hashmap)
             (synchronator config)
             (synchronator identity)
             (synchronator fs)
             (synchronator netlayer)
             (synchronator json))

(test-begin "config")

(define work "/tmp/oos-config-unit")
(ensure-directory-tree work)

(define (write-config name text)
  (let ((path (string-append work "/" name)))
    (write-text-file path text)
    path))

(define valid-json
  "{
     \"state\": \"state\",
     \"poll_interval\": 2,
     \"ui\": { \"bind\": \"127.0.0.1\", \"port\": 8384 },
     \"folders\": [
       { \"id\": \"notes\", \"name\": \"Notes\", \"path\": \"notes\", \"mode\": \"share\" },
       { \"id\": \"inbox\", \"name\": \"Inbox\", \"path\": \"inbox\", \"mode\": \"join\",
         \"sturdyref\": \"ocapn://peer.veilid/s/abc?dht=xyz\", \"access\": \"read-only\" }
     ]
   }")

(let* ((path (write-config "valid.json" valid-json))
       (config (load-config path))
       (folders (config-folders config)))
  (test-equal "config state is resolved beside the file"
    (string-append work "/state")
    (config-state config))
  (test-equal "config poll interval is parsed" 2 (config-poll-interval config))
  (test-equal "config ui port is parsed" 8384 (config-ui-port config))
  (test-equal "config ui bind stays on loopback" "127.0.0.1" (config-ui-bind config))
  (test-equal "config lists both folders" 2 (length folders))
  (test-assert "config reports mixed share and join folders"
    (and (config-has-share? config) (config-has-join? config)))
  (let ((notes (car folders))
        (inbox (cadr folders)))
    (test-equal "share folder keeps its id" "notes" (folder-id notes))
    (test-equal "share folder keeps its display name" "Notes" (folder-name notes))
    (test-equal "share folder path is resolved" (string-append work "/notes") (folder-path notes))
    (test-assert "share folder is share mode" (folder-share? notes))
    (test-equal "join folder keeps read-only access" "read-only" (folder-access inbox))
    (test-assert "join folder keeps its sturdyref"
      (string-prefix? "ocapn://" (folder-sturdyref inbox)))))

(test-assert "folder ids accept letters, digits, dash, and underscore"
  (valid-folder-id? "notes_2"))
(test-assert "folder ids reject path separators"
  (not (valid-folder-id? "../notes")))

(define (load-fails? text)
  (catch #t
    (lambda ()
      (load-config (write-config "bad.json" text))
      #f)
    (lambda _ #t)))

(test-assert "config rejects an empty folder list"
  (load-fails? "{ \"state\": \"state\", \"folders\": [] }"))
(test-assert "config rejects a join folder without a sturdyref"
  (load-fails? "{ \"state\": \"state\", \"folders\": [ { \"id\": \"inbox\", \"path\": \"inbox\", \"mode\": \"join\" } ] }"))
(test-assert "config rejects duplicate folder ids"
  (load-fails? "{ \"state\": \"state\", \"folders\": [ { \"id\": \"notes\", \"path\": \"a\", \"mode\": \"share\" }, { \"id\": \"notes\", \"path\": \"b\", \"mode\": \"share\" } ] }"))
(test-assert "config rejects a non-loopback UI bind"
  (load-fails? "{ \"state\": \"state\", \"ui\": { \"bind\": \"0.0.0.0\", \"port\": 8384 }, \"folders\": [ { \"id\": \"notes\", \"path\": \"notes\", \"mode\": \"share\" } ] }"))
(test-assert "config rejects an unknown folder mode"
  (load-fails? "{ \"state\": \"state\", \"folders\": [ { \"id\": \"notes\", \"path\": \"notes\", \"mode\": \"mirror\" } ] }"))

(define state-dir (string-append work "/peer-state"))
(ensure-directory-tree state-dir)
(let* ((swiss-a (make-bytevector 32 3))
       (swiss-b (make-bytevector 32 9))
       (peer (make-ocapn-peer 'veilid "peerdesignator"
                              (hashmap ("dht" (dht-key->hint "VLD0:peer-record")))))
       (notes-ro (make-persisted-sturdyref peer swiss-a))
       (notes-rw (make-persisted-sturdyref peer swiss-b))
       (journal-ro (make-persisted-sturdyref peer (make-bytevector 32 4)))
       (journal-rw (make-persisted-sturdyref peer (make-bytevector 32 5))))
  (save-folder-sturdyrefs state-dir "notes" notes-ro notes-rw)
  (save-folder-sturdyrefs state-dir "journal" journal-ro journal-rw)
  (let ((notes (load-folder-sturdyrefs state-dir "notes"))
        (journal (load-folder-sturdyrefs state-dir "journal")))
    (test-equal "notes read-only sturdyref is persisted per folder"
      notes-ro (car notes))
    (test-equal "notes read-write sturdyref is persisted per folder"
      notes-rw (cdr notes))
    (test-equal "journal sturdyrefs stay isolated from notes"
      journal-ro (car journal))
    (test-assert "per-folder swiss numbers survive a reload"
      (equal? swiss-a (sturdyref-swiss (car (load-folder-sturdyrefs state-dir "notes"))))))
  (test-assert "missing folder identity returns false"
    (not (load-folder-sturdyrefs state-dir "missing"))))

(let ((runner (test-runner-current)))
  (test-end "config")
  (exit (if (zero? (test-runner-fail-count runner)) 0 1)))
