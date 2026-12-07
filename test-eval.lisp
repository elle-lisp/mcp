#!/usr/bin/env elle
(elle/epoch 22)
;; test-eval.lisp — integration test for the eval tool: a handle per
;; result, composition through handles, captured output, errors, timeouts.
;;
;; Usage:
;;   elle test-eval.lisp                          # elle on the PATH
;;   elle test-eval.lisp ../target/release/elle

(def t ((import "./test-lib")))
(def check t:check)

(println "── MCP eval tool test ──")
(println "  elle-bin:  " (t:elle-bin))

(with-temp-dir dir
  (def server (t:start-server (path/join dir "store")))
  (def c (t:client (get server :stdin) (get server :stdout)))

  (defn eval-tool [args]
    "Call eval with ARGS; answer [response payload], the payload parsed when
     the call is not an error."
    (let [r (t:call-tool c "eval" args)]
      [r (if (t:tool-error? r) nil (t:tool-json r))]))

  (defer (subprocess/kill server)
    (check "initialize" (not (nil? (ev/timeout 10 (fn [] (t:initialize c)))))
      "no answer within 10 seconds")

    (let [tools (get (get (t:request c "tools/list" {}) "result") "tools")]
      (check "tools/list: eval is listed"
        (not (nil? (find (fn [tool] (= (get tool "name") "eval")) tools)))
        "no eval tool"))

    ;; ── values and handles ─────────────────────────────────────────────
    (def [r42 v42] (eval-tool {:lambda "(fn [] 42)"}))
    (check "nullary: ok" (get v42 "ok") (t:tool-text r42))
    (check "nullary: kind is :integer" (= (get v42 "kind") ":integer") (t:tool-text r42))
    (check "nullary: has a handle" (not (nil? (get v42 "handle"))) (t:tool-text r42))
    (def h42 (get v42 "handle"))

    (def [r43 v43] (eval-tool {:lambda "(fn [n] (+ n 1))" :inputs [h42]}))
    (check "unary: ok" (get v43 "ok") (t:tool-text r43))
    (def h43 (get v43 "handle"))

    (let [[r v] (eval-tool {:lambda "(fn [v] (println v) v)" :inputs [h43]})]
      (check "stdout: println is captured" (string/contains? (get v "stdout") "43")
        (t:tool-text r)))

    (let [[r v] (eval-tool {:lambda "(fn [a b] (+ a b))" :inputs [h42 h43]})]
      (check "two inputs: ok" (get v "ok") (t:tool-text r))
      (let [[r2 v2] (eval-tool {:lambda "(fn [s] (println s))" :inputs [(get v "handle")]})]
        (check "two inputs: the sum is 85" (string/contains? (get v2 "stdout") "85")
          (t:tool-text r2))))

    (let [[r v] (eval-tool {:lambda "(fn [] \"hello world\")"})]
      (check "string: kind is :string" (= (get v "kind") ":string") (t:tool-text r)))

    (let [[r v] (eval-tool {:lambda "(fn [] [1 2 3 4 5])"})]
      (check "array: kind is :array" (= (get v "kind") ":array") (t:tool-text r))
      (check "array: the shape counts 5" (= (get (get v "shape") "count") 5) (t:tool-text r)))

    (let [[r v] (eval-tool {:lambda "(fn [] :no-inputs)"})]
      (check "no inputs: kind is :keyword" (= (get v "kind") ":keyword") (t:tool-text r)))

    (let [[r v] (eval-tool {:lambda "(fn [] (+ 1 2 3))"})]
      (check "duration: present and positive" (> (get v "duration_ns") 0) (t:tool-text r)))

    ;; ── errors ─────────────────────────────────────────────────────────
    (def [rerr verr] (eval-tool {:lambda "(fn [] (error {:error :boom :message \"kaboom\"}))"}))
    (check "raise: ok is false" (= (get verr "ok") false) (t:tool-text rerr))
    (check "raise: kind is :error" (= (get verr "kind") ":error") (t:tool-text rerr))

    (let [[r v] (eval-tool {:lambda "(fn [e] (get e :message))" :inputs [(get verr "handle")]})]
      (check "raise: the error's handle reads back"
        (and (get v "ok") (= (get v "kind") ":string")) (t:tool-text r)))

    (let [[r v] (eval-tool {:lambda "(fn [] (eprintln \"debug info\") :ok)"})]
      (check "stderr: eprintln is captured"
        (string/contains? (get v "stderr") "debug info") (t:tool-text r)))

    (let [[r v] (eval-tool {:lambda "(fn [] (ev/sleep 100))" :timeout_ms 200})]
      (check "timeout: ok is false and kind is :error"
        (and (= (get v "ok") false) (= (get v "kind") ":error")) (t:tool-text r)))

    (let [[r _] (eval-tool {:lambda "(fn [x] x)" :inputs ["nonexistent-handle-12345"]})]
      (check "unknown handle: an error" (t:tool-error? r) (t:tool-text r)))

    (let [[r _] (eval-tool {:lambda "(fn [a b] (+ a b))" :inputs [h42]})]
      (check "arity mismatch: an error" (t:tool-error? r) (t:tool-text r)))

    (let [[r _] (eval-tool {:lambda "42"})]
      (check "not callable: an error" (t:tool-error? r) (t:tool-text r)))

    (println "")
    (println "all eval tests passed.")))
