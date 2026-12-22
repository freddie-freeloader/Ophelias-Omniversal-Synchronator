;;; Command-line entry for one Synchronator peer.

(use-modules (synchronator peer)
             (synchronator config))

(define (opt args name)
  (let loop ((rest args))
    (cond
     ((null? rest) #f)
     ((and (string=? (car rest) name) (pair? (cdr rest)))
      (cadr rest))
     (else (loop (cdr rest))))))

(define (flag? args name)
  (and (member name args) #t))

(define (ui-port-arg args)
  (or (opt args "--ui-port")
      (and (flag? args "--ui") "8384")))

(define (dump-launch-config path)
  (let ((config (load-config path)))
    (format #t "state=~a\n" (config-state config))
    (format #t "ui_port=~a\n" (or (config-ui-port config) ""))
    (format #t "ui_bind=~a\n" (config-ui-bind config))))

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
                 (opt rest "--refs")
                 (ui-port-arg rest)))
     ((string=? cmd "join")
      (run-join (opt rest "--folder")
                (opt rest "--state")
                (opt rest "--socket")
                (opt rest "--sturdyref")
                (or (opt rest "--mode") "read-write")
                (ui-port-arg rest)))
     ((or (string=? cmd "run") (string=? cmd "--config"))
      (let ((config-path (or (opt rest "--config")
                             (and (string=? cmd "--config") (opt args "--config"))
                             (and (pair? rest) (not (string-prefix? "-" (car rest)))
                                  (car rest)))))
        (unless config-path
          (error "run requires --config PATH"))
        (run-config config-path
                    (opt rest "--socket")
                    #:refs-path (opt rest "--refs")
                    #:ui-port (ui-port-arg rest))))
     ((string=? cmd "dump-config")
      (let ((config-path (or (opt rest "--config")
                             (and (pair? rest) (car rest)))))
        (unless config-path
          (error "dump-config requires --config PATH"))
        (dump-launch-config config-path)))
     (else (error "unknown command" cmd)))))

(main (cdr (command-line)))
