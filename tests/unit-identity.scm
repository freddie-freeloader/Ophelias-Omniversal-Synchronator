#!/usr/bin/env guile
!#
;;; Persistent identity and DHT sturdyref hint tests. These do not touch Veilid.

(add-to-load-path
 (string-append (dirname (current-filename)) "/../scheme"))

(use-modules (srfi srfi-64)
             (rnrs bytevectors)
             (goblins ocapn ids)
             (goblins utils hashmap)
             (synchronator identity)
             (synchronator netlayer)
             (synchronator fs))

(test-begin "identity")

(define state-dir "/tmp/oos-identity-unit")
(ensure-directory state-dir)

(let ((first (load-or-create-designator state-dir))
      (second (load-or-create-designator state-dir)))
  (test-assert "designator is persisted"
    (and (string? first) (string=? first second))))

(save-dht-identity state-dir "VLD0:record-key" "VLD0:owner-secret")
(let ((loaded (load-dht-identity state-dir)))
  (test-equal "dht record key round trip" "VLD0:record-key" (car loaded))
  (test-equal "dht owner keypair round trip" "VLD0:owner-secret" (cdr loaded)))

(let* ((record-key "VLD0:abc123")
       (hint (dht-key->hint record-key)))
  (test-equal "dht hint round trip" record-key (hint->dht-key hint))
  (test-assert "dht hint is URI-safe"
    (not (string-index hint #\:))))

(let* ((swiss (make-bytevector 32 7))
       (peer (make-ocapn-peer 'veilid "peerdesignator"
                              (hashmap ("dht" (dht-key->hint "VLD0:peer-record")))))
       (sturdy (make-persisted-sturdyref peer swiss)))
  (test-assert "persisted sturdyref uses a dht hint"
    (string-contains sturdy "dht="))
  (test-equal "dht hint extracted from sturdyref"
    (dht-key->hint "VLD0:peer-record")
    (sturdyref-dht-hint sturdy))
  (test-assert "swiss number extracted from sturdyref"
    (equal? swiss (sturdyref-swiss sturdy)))
  (save-sturdyrefs state-dir sturdy sturdy)
  (let ((loaded (load-sturdyrefs state-dir)))
    (test-equal "read-only sturdyref persisted" sturdy (car loaded))
    (test-equal "read-write sturdyref persisted" sturdy (cdr loaded))))

(let ((runner (test-runner-current)))
  (test-end "identity")
  (exit (if (zero? (test-runner-fail-count runner)) 0 1)))
