;;; CapTP-over-Veilid frames.
;;;
;;; Veilid app messages are datagrams of at most 32768 bytes. A frame is:
;;;   magic "OOS1" | type u8 | session 16 | msg-id u32
;;;   chunk-index u16 | chunk-count u16 | payload-len u32 | payload
;;;
;;; type 1 = HELLO, type 2 = CapTP chunk.

(define-module (synchronator framing)
  #:use-module (rnrs bytevectors)
  #:use-module (synchronator bytes)
  #:export (veilid-max-message
            frame-header-size
            max-chunk-payload
            frame-type-hello
            frame-type-captp
            encode-frame
            decode-frame
            chunk-payload
            make-reassembler
            reassembler-add!
            encode-hello
            decode-hello))

(define veilid-max-message 32768)
(define frame-header-size 33)
(define max-chunk-payload (- veilid-max-message frame-header-size))
(define frame-type-hello 1)
(define frame-type-captp 2)
(define magic (utf8->bv "OOS1"))

(define (encode-frame type session msg-id chunk-index chunk-count payload)
  (unless (= (bytevector-length session) 16)
    (error "session id must be 16 bytes"))
  (let* ((plen (bytevector-length payload))
         (out (make-bytevector (+ frame-header-size plen))))
    (when (> (+ frame-header-size plen) veilid-max-message)
      (error "frame exceeds Veilid message limit" plen))
    (bytevector-copy! magic 0 out 0 4)
    (bytevector-u8-set! out 4 type)
    (bytevector-copy! session 0 out 5 16)
    (bytevector-u8-set! out 21 (logand (ash msg-id -24) #xff))
    (bytevector-u8-set! out 22 (logand (ash msg-id -16) #xff))
    (bytevector-u8-set! out 23 (logand (ash msg-id -8) #xff))
    (bytevector-u8-set! out 24 (logand msg-id #xff))
    (bytevector-u8-set! out 25 (ash chunk-index -8))
    (bytevector-u8-set! out 26 (logand chunk-index #xff))
    (bytevector-u8-set! out 27 (ash chunk-count -8))
    (bytevector-u8-set! out 28 (logand chunk-count #xff))
    (bytevector-u8-set! out 29 (logand (ash plen -24) #xff))
    (bytevector-u8-set! out 30 (logand (ash plen -16) #xff))
    (bytevector-u8-set! out 31 (logand (ash plen -8) #xff))
    (bytevector-u8-set! out 32 (logand plen #xff))
    (bytevector-copy! payload 0 out 33 plen)
    out))

(define (decode-frame bv)
  (when (< (bytevector-length bv) frame-header-size)
    (error "short Veilid frame"))
  (unless (bytevector=? (bytevector-slice bv 0 4) magic)
    (error "bad frame magic"))
  (let* ((type (bytevector-u8-ref bv 4))
         (session (bytevector-slice bv 5 21))
         (msg-id (read-u32 bv 21))
         (chunk-index (read-u16 bv 25))
         (chunk-count (read-u16 bv 27))
         (plen (read-u32 bv 29)))
    (unless (= (bytevector-length bv) (+ frame-header-size plen))
      (error "frame length mismatch" plen (bytevector-length bv)))
    (list type session msg-id chunk-index chunk-count
          (bytevector-slice bv 33 (bytevector-length bv)))))

(define (chunk-payload payload)
  (let* ((len (bytevector-length payload))
         (count (max 1 (ceiling-quotient len max-chunk-payload))))
    (when (> count 65535)
      (error "payload needs too many chunks" len))
    (let loop ((i 0) (acc '()))
      (if (= i count)
          (reverse acc)
          (let* ((start (* i max-chunk-payload))
                 (end (min len (+ start max-chunk-payload))))
            (loop (1+ i)
                  (cons (bytevector-slice payload start end) acc)))))))

(define (make-reassembler)
  (make-hash-table))

(define (reassembler-key session msg-id)
  (string-append (hex-encode session) ":" (number->string msg-id)))

(define (reassembler-add! table session msg-id chunk-index chunk-count payload)
  (let* ((key (reassembler-key session msg-id))
         (slot (or (hash-ref table key)
                   (let ((fresh (make-vector chunk-count #f)))
                     (hash-set! table key fresh)
                     fresh))))
    (unless (= (vector-length slot) chunk-count)
      (error "chunk-count changed mid-message"))
    (vector-set! slot chunk-index payload)
    (if (let loop ((i 0))
          (cond ((= i chunk-count) #t)
                ((vector-ref slot i) (loop (1+ i)))
                (else #f)))
        (let* ((total (let sum ((i 0) (n 0))
                        (if (= i chunk-count)
                            n
                            (sum (1+ i) (+ n (bytevector-length (vector-ref slot i)))))))
               (out (make-bytevector total)))
          (let loop ((i 0) (off 0))
            (when (< i chunk-count)
              (let ((part (vector-ref slot i)))
                (bytevector-copy! part 0 out off (bytevector-length part))
                (loop (1+ i) (+ off (bytevector-length part))))))
          (hash-remove! table key)
          out)
        #f)))

(define (encode-hello session designator route-blob)
  (let* ((d (utf8->bv designator))
         (dlen (bytevector-length d))
         (payload (make-bytevector (+ 1 dlen (bytevector-length route-blob)))))
    (when (> dlen 255)
      (error "designator too long"))
    (bytevector-u8-set! payload 0 dlen)
    (bytevector-copy! d 0 payload 1 dlen)
    (bytevector-copy! route-blob 0 payload (+ 1 dlen) (bytevector-length route-blob))
    (encode-frame frame-type-hello session 0 0 1 payload)))

(define (decode-hello payload)
  (when (< (bytevector-length payload) 1)
    (error "short hello"))
  (let* ((dlen (bytevector-u8-ref payload 0))
         (need (+ 1 dlen)))
    (when (< (bytevector-length payload) need)
      (error "truncated hello designator"))
    (values (bv->utf8 (bytevector-slice payload 1 need))
            (bytevector-slice payload need (bytevector-length payload)))))
