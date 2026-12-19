#!/usr/bin/env guile
!#
;;; Framing unit tests. These do not touch Veilid.

(add-to-load-path
 (string-append (dirname (current-filename)) "/../scheme"))

(use-modules (srfi srfi-1)
             (srfi srfi-64)
             (ice-9 match)
             (rnrs bytevectors)
             (synchronator framing)
             (synchronator bytes)
             (synchronator json))

(test-begin "framing")

(test-equal "json round trip"
  '(("ok" . #t) ("n" . 3))
  (json-decode (json-encode '(("ok" . #t) ("n" . 3)))))

(let* ((session (random-bytes 16))
       (payload (make-bytevector 40000 7))
       (chunks (chunk-payload payload))
       (table (make-reassembler)))
  (test-assert "large payload splits under the Veilid limit"
    (> (length chunks) 1))
  (test-assert "each chunk fits in one Veilid message"
    (every (lambda (chunk)
             (<= (bytevector-length chunk) max-chunk-payload))
           chunks))
  (let ((rebuilt
         (let loop ((i 0) (rest chunks) (last #f))
           (if (null? rest)
               last
               (loop (1+ i) (cdr rest)
                     (reassembler-add! table session 1 i (length chunks) (car rest)))))))
    (test-assert "reassembled payload matches"
      (bytevector=? rebuilt payload))))

(let* ((session (random-bytes 16))
       (blob (random-bytes 40))
       (frame (encode-hello session "abc" blob)))
  (match (decode-frame frame)
    ((type sess msg-id idx count body)
     (test-equal type frame-type-hello)
     (call-with-values (lambda () (decode-hello body))
       (lambda (designator route)
         (test-equal designator "abc")
         (test-assert (bytevector=? route blob)))))))

(let ((runner (test-runner-current)))
  (test-end "framing")
  (exit (if (zero? (test-runner-fail-count runner)) 0 1)))
