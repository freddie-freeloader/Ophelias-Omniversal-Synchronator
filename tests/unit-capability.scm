#!/usr/bin/env guile
!#
;;; Local capability checks. These do not touch Veilid.

(add-to-load-path
 (string-append (dirname (current-filename)) "/../scheme"))

(use-modules (srfi srfi-64)
             (goblins)
             (goblins vat)
             (synchronator sync)
             (synchronator fs))

(test-begin "capability")

(define folder "/tmp/oos-capability-unit")
(ensure-directory folder)

(define vat (spawn-vat #:name "capability-unit"))
(define host+ro
  (with-vat vat
    (let ((host (spawn ^folder-host folder)))
      (list host (read-only-facet host)))))
(define host (car host+ro))
(define ro (cadr host+ro))

(test-equal "host advertises read-write"
  'read-write
  (with-vat vat ($ host 'access)))

(test-equal "read-only wrapper advertises read"
  'read
  (with-vat vat ($ ro 'access)))

(test-assert "read-only wrapper rejects write-file"
  (catch #t
    (lambda ()
      (with-vat vat ($ ro 'write-file "nope.txt" #vu8(1 2 3)))
      #f)
    (lambda _ #t)))

(test-assert "read-only wrapper rejects delete-file"
  (catch #t
    (lambda ()
      (with-vat vat ($ ro 'delete-file "nope.txt"))
      #f)
    (lambda _ #t)))

(test-assert "rejected write did not create a file"
  (not (file-exists? (string-append folder "/nope.txt"))))

(let ((runner (test-runner-current)))
  (test-end "capability")
  (exit (if (zero? (test-runner-fail-count runner)) 0 1)))
