;;; Command-line entry for one Synchronator peer.

(use-modules (synchronator peer))

(define (opt args name)
  (let loop ((rest args))
    (cond
     ((null? rest) #f)
     ((and (string=? (car rest) name) (pair? (cdr rest)))
      (cadr rest))
     (else (loop (cdr rest))))))

(define (main args)
  (when (null? args)
    (error "missing command"))
  (let ((cmd (car args))
        (rest (cdr args)))
    (cond
     ((string=? cmd "share")
      (run-share (opt rest "--folder")
                 (opt rest "--state")
                 (opt rest "--socket")
                 (opt rest "--refs")))
     ((string=? cmd "join")
      (run-join (opt rest "--folder")
                (opt rest "--state")
                (opt rest "--socket")
                (opt rest "--sturdyref")
                (or (opt rest "--mode") "read-write")))
     (else (error "unknown command" cmd)))))

(main (cdr (command-line)))
