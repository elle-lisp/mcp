(elle/epoch 22)
;; fixtures/sample.lisp — the program test-semantic.lisp and test-graph.lisp
;; analyze. Each function is here for one fact a test checks: add can raise,
;; make-counter is silent, shout and greet do I/O, double calls add, and
;; greet's closure carries slots the compiler adds.

(defn add [a b]
  "Add two numbers."
  (+ a b))

(defn double [x]
  (add x x))

(defn shout [s]
  (println s))

(defn greet [name]
  (shout (string "hello " name)))

(defn make-counter []
  (var n 0)
  (fn [] (assign n (+ n 1)) n))
