;;; Enliven a read-only sturdyref and confirm write-file is rejected.

(use-modules (synchronator bridge)
             (synchronator netlayer)
             (synchronator peer)
             (synchronator fs)
             (goblins)
             (goblins vat)
             (goblins ocapn captp)
             (goblins ocapn ids)
             (rnrs bytevectors))

(define (opt args name)
  (let loop ((rest args))
    (cond
     ((null? rest) #f)
     ((and (string=? (car rest) name) (pair? (cdr rest))) (cadr rest))
     (else (loop (cdr rest))))))

(define args (cdr (command-line)))
(define state (opt args "--state"))
(define socket (opt args "--socket"))
(define sturdyref (opt args "--sturdyref"))

(ensure-directory state)
(define bridge (bridge-connect socket))
(bridge-wait-attached bridge 120000)
(call-with-values (lambda () (bridge-new-route bridge))
  (lambda (route-id route-blob)
    (define designator (make-veilid-designator))
    (define vat (spawn-vat #:name "ro-reject"))
    (define mycapn
      (with-vat vat
        (spawn-mycapn
         (spawn ^veilid-netlayer bridge designator route-blob route-id vat))))
    (define remote
      (wait-vow vat
                (with-vat vat
                  ($ mycapn 'enliven (string->ocapn-id sturdyref)))
                180))
    (define access (wait-vow vat (with-vat vat (<- remote 'access)) 60))
    (unless (eq? access 'read)
      (format (current-error-port) "expected read access, got ~a\n" access)
      (exit 1))
    (let ((box (list 'pending)))
      (with-vat vat
        (on (<- remote 'write-file "nope.txt" (string->utf8 "nope"))
            (lambda (value)
              (set-car! box (cons 'ok value)))
            #:catch (lambda (err)
                      (set-car! box (cons 'error err)))))
      (let loop ((left 60))
        (when (and (eq? (car box) 'pending) (> left 0))
          (usleep 50000)
          (loop (- left 0.05))))
      (cond
       ((and (pair? (car box)) (eq? (caar box) 'error))
        (format #t "read-only write rejected: ~a\n" (cdar box))
        (exit 0))
       ((eq? (car box) 'pending)
        (format (current-error-port) "write-file neither returned nor rejected\n")
        (exit 1))
       (else
        (format (current-error-port) "read-only write unexpectedly succeeded: ~a\n" (car box))
        (exit 1))))))
