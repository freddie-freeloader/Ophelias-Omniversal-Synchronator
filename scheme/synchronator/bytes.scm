;;; Bytevector helpers used by framing and the folder store.

(define-module (synchronator bytes)
  #:use-module (rnrs bytevectors)
  #:use-module (ice-9 binary-ports)
  #:export (u8-list->bytevector
            bytevector-slice
            write-u16
            write-u32
            read-u16
            read-u32
            utf8->bv
            bv->utf8
            random-bytes
            hex-encode))

(define (u8-list->bytevector bytes)
  (let* ((len (length bytes))
         (bv (make-bytevector len)))
    (let loop ((i 0) (rest bytes))
      (if (null? rest)
          bv
          (begin
            (bytevector-u8-set! bv i (car rest))
            (loop (1+ i) (cdr rest)))))))

(define (bytevector-slice bv start end)
  (let* ((len (- end start))
         (out (make-bytevector len)))
    (bytevector-copy! bv start out 0 len)
    out))

(define (write-u16 port n)
  (put-u8 port (ash n -8))
  (put-u8 port (logand n #xff)))

(define (write-u32 port n)
  (put-u8 port (ash n -24))
  (put-u8 port (logand (ash n -16) #xff))
  (put-u8 port (logand (ash n -8) #xff))
  (put-u8 port (logand n #xff)))

(define (read-u16 bv offset)
  (logior (ash (bytevector-u8-ref bv offset) 8)
          (bytevector-u8-ref bv (+ offset 1))))

(define (read-u32 bv offset)
  (logior (ash (bytevector-u8-ref bv offset) 24)
          (ash (bytevector-u8-ref bv (+ offset 1)) 16)
          (ash (bytevector-u8-ref bv (+ offset 2)) 8)
          (bytevector-u8-ref bv (+ offset 3))))

(define (utf8->bv str)
  (string->utf8 str))

(define (bv->utf8 bv)
  (utf8->string bv))

(define (random-bytes n)
  (let ((bv (make-bytevector n)))
    (call-with-input-file "/dev/urandom"
      (lambda (port)
        (unless (= n (get-bytevector-n! port bv 0 n))
          (error "short read from /dev/urandom"))))
    bv))

(define (hex-encode bv)
  (define hex "0123456789abcdef")
  (let* ((len (bytevector-length bv))
         (out (make-string (* 2 len))))
    (do ((i 0 (1+ i)))
        ((= i len) out)
      (let ((b (bytevector-u8-ref bv i)))
        (string-set! out (* 2 i) (string-ref hex (ash b -4)))
        (string-set! out (+ 1 (* 2 i)) (string-ref hex (logand b 15)))))))
