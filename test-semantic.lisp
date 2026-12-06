#!/usr/bin/env elle
(elle/epoch 22)
;; test-semantic.lisp — integration test for the analysis and refactoring
;; tools, over fixtures/sample.lisp, and for the file watcher's
;; notifications, on stdio and to each connection in listen mode.
;;
;; fixtures/sample.lisp says which fact each of its functions stands for.
;;
;; Usage:
;;   elle test-semantic.lisp                          # elle on the PATH
;;   elle test-semantic.lisp ../target/release/elle

(def t ((import "./test-lib")))
(def check t:check)
(def sample "fixtures/sample.lisp")

(println "── MCP semantic tools test ──")
(println "  elle-bin:  " (t:elle-bin))

(defn line-of [text prefix]
  "The first line of TEXT that starts with PREFIX, trimmed, or nil."
  (find (fn [l] (string/starts-with? l prefix))
        (map string/trim (string/split text "\n"))))

(defn has-all? [text words]
  "Whether TEXT holds every one of WORDS."
  (all? (fn [w] (string/contains? text w)) words))

(with-temp-dir dir
  (def server (t:start-server (path/join dir "store")))
  (def c (t:client (get server :stdin) (get server :stdout)))

  (defer (subprocess/kill server)
    (t:initialize c)

    ;; ── analyze_file ───────────────────────────────────────────────────
    (let [r (t:call-tool c "analyze_file" {:path sample})
          text (t:tool-text r)
          io (line-of text "I/O (")]
      (check "analyze_file: answers" (not (t:tool-error? r)) text)
      (check "analyze_file: counts five functions"
        (string/contains? text "Functions: 5") text)
      (check "analyze_file: make-counter alone is silent"
        (= (line-of text "Silent (") "Silent (1): make-counter") text)
      (check "analyze_file: greet and shout do I/O, and nothing else does"
        (and io (string/starts-with? io "I/O (2):") (has-all? io ["greet" "shout"]))
        text))

    (let [r (t:call-tool c "sparql_query"
              {:query (string "ASK { ?f a <urn:elle:Fn> ; <urn:elle:name> \"greet\" ; "
                              "<urn:elle:file> \"" sample "\" ; "
                              "<urn:elle:signal-io> \"true\" }")})]
      (check "analyze_file: loads the file's triples" (= (t:tool-text r) "true")
        (t:tool-text r)))

    (let [r (t:call-tool c "analyze_file" {:path "fixtures/no-such-file.lisp"})]
      (check "analyze_file: a missing file is an error that names it"
        (and (t:tool-error? r) (string/contains? (t:tool-text r) "no-such-file.lisp"))
        (t:tool-text r)))

    ;; ── portrait ───────────────────────────────────────────────────────
    (let [r (t:call-tool c "portrait" {:path sample})]
      (check "portrait: a module portrait answers"
        (and (not (t:tool-error? r)) (not (empty? (string/trim (t:tool-text r)))))
        (t:tool-text r)))

    (let [r (t:call-tool c "portrait" {:path sample :function "add"})
          text (t:tool-text r)]
      (check "portrait: a function portrait names the function and its composition"
        (and (not (t:tool-error? r)) (has-all? text ["add" "Composition"]))
        text))

    ;; ── signal_query ───────────────────────────────────────────────────
    (let [text (t:tool-text (t:call-tool c "signal_query" {:path sample :query "silent"}))]
      (check "signal_query silent: make-counter and not add"
        (and (string/contains? text "make-counter") (not (string/contains? text "add")))
        text))

    (let [text (t:tool-text (t:call-tool c "signal_query" {:path sample :query "io"}))]
      (check "signal_query io: greet and shout" (has-all? text ["greet" "shout"]) text))

    (let [r (t:call-tool c "signal_query" {:path sample :query "jit-eligible"})]
      (check "signal_query: an unknown query is an error" (t:tool-error? r) (t:tool-text r)))

    ;; ── impact ─────────────────────────────────────────────────────────
    (let [text (t:tool-text (t:call-tool c "impact" {:path sample :function "add"}))]
      (check "impact: add is called by double"
        (has-all? text ["Called by (1 callers)" "double"]) text))

    (let [text (t:tool-text (t:call-tool c "impact" {:path sample :function "greet"}))]
      (check "impact: greet captures shout"
        (has-all? text ["Captures:" "shout"]) text)
      (check "impact: a capture the compiler adds is not listed"
        (not (string/contains? text "nil (")) text))

    (let [text (t:tool-text (t:call-tool c "impact" {:path sample :function "shout"}))]
      (check "impact: greet calls shout, which is not silent"
        (and (string/contains? text "greet") (not (string/contains? text "caller is silent")))
        text))

    ;; ── verify_invariants ──────────────────────────────────────────────
    (let [text (t:tool-text (t:call-tool c "verify_invariants" {:path "fixtures/invariants.lisp"}))]
      (check "verify_invariants: both invariants hold"
        (string/contains? text "2 passed, 0 failed") text))

    ;; ── refactoring ────────────────────────────────────────────────────
    (let [r (t:call-tool c "compile_rename" {:path sample :old_name "add" :new_name "plus"})
          result (t:tool-json r)]
      (check "compile_rename: renames the definition and the call"
        (and (has-all? (get result "source") ["(defn plus [a b]" "(plus x x)"])
             (= (get result "edits") 2))
        (t:tool-text r)))

    (let [r (t:call-tool c "compile_extract" {:path sample :from "greet" :start_line 18
                                              :end_line 18 :name "hello-line"})
          result (t:tool-json r)]
      (check "compile_extract: makes the new function with its free names"
        (and (string/contains? (get result "new-function") "(defn hello-line")
             (= (get result "captures") ["shout" "name"]))
        (t:tool-text r)))

    (let [r (t:call-tool c "compile_parallelize" {:path sample :functions ["add" "double"]})]
      (check "compile_parallelize: add and double share no mutable capture"
        (= (get (t:tool-json r) "safe") true) (t:tool-text r)))

    ;; ── trace ──────────────────────────────────────────────────────────
    (let [r (t:call-tool c "trace" {:path sample :function "greet"})
          text (t:tool-text r)]
      (check "trace: follows greet's calls"
        (and (not (t:tool-error? r)) (has-all? text ["[elle] shout" "[elle] string"]))
        text))

    (println "")
    (println "semantic tool tests passed.")))

;; ── the watcher: a changed file is analyzed again ───────────────────────

(println "")
(println "── watcher ──")

(def quiet "(elle/epoch 22)\n(defn add [a b] (+ a b))\n")
(def loud "(elle/epoch 22)\n(defn add [a b] (println a) (+ a b))\n")
; A save in two steps passes through this: add is not there yet.
(def half "(elle/epoch 22)\n")

(defn updated-add-io? [n]
  "Whether notification N announces that add's io signal changed."
  (and n (find (fn [ch] (and (= (get ch "name") "add") (= (get ch "field") "io")))
               (get (get n "params") "signal_changes"))))

(with-temp-dir dir
  (file/write (path/join dir "watched.lisp") quiet)
  (def server (t:start-server-in dir (path/join dir "store")))
  (def c (t:client (get server :stdin) (get server :stdout)))

  (defer (subprocess/kill server)
    (t:initialize c)
    (t:recv-notification c "notifications/model/populated")
    (let [r (t:call-tool c "analyze_file" {:path "watched.lisp"})]
      (check "watcher: the file is analyzed" (not (t:tool-error? r)) (t:tool-text r)))

    ; Two writes well inside the server's 250 ms quiet period: the server
    ; must analyze only the second, never the half-written file.
    (file/write (path/join dir "watched.lisp") half)
    (ev/sleep 0.02)
    (file/write (path/join dir "watched.lisp") loud)
    (let [n (ev/timeout 10 (fn [] (t:recv-notification c "notifications/model/updated")))]
      (check "watcher: a changed signal is announced" (updated-add-io? n) (json/serialize n))
      (check "watcher: a burst of writes is analyzed once, when finished"
        (and n (empty? (get (get n "params") "functions_removed"))) (json/serialize n)))

    (let [text (t:tool-text (t:call-tool c "signal_query" {:path "watched.lisp" :query "io"}))]
      (check "watcher: the analysis is the new one" (string/contains? text "add") text))

    (println "")
    (println "watcher tests passed.")))

;; ── listen mode: notifications reach every connection ───────────────────

(println "")
(println "── notifications in listen mode ──")

(with-temp-dir dir
  (def sock (path/join dir "mcp.sock"))
  (file/write (path/join dir "watched.lisp") quiet)
  (def server (t:start-server-in dir (path/join dir "store")
                                 "--listen" (string "unix://" sock)))

  (defer (subprocess/kill server)
    (def c1 (t:connect sock))
    (check "listen: connection 1 opens" c1 "the server never accepted a connection")
    (t:initialize c1)
    (check "listen: connection 1 gets populated"
      (ev/timeout 10 (fn [] (t:recv-notification c1 "notifications/model/populated")))
      "never arrived")

    ; Population has ended, so this connection opens after it.
    (def c2 (t:connect sock))
    (t:initialize c2)
    (check "listen: a connection opened after population gets populated"
      (ev/timeout 10 (fn [] (t:recv-notification c2 "notifications/model/populated")))
      "never arrived")

    (let [r (t:call-tool c1 "analyze_file" {:path "watched.lisp"})]
      (check "listen: the file is analyzed" (not (t:tool-error? r)) (t:tool-text r)))

    (file/write (path/join dir "watched.lisp") loud)
    (let [n (ev/timeout 10 (fn [] (t:recv-notification c1 "notifications/model/updated")))]
      (check "listen: connection 1 gets updated" (updated-add-io? n) (json/serialize n)))
    (let [n (ev/timeout 10 (fn [] (t:recv-notification c2 "notifications/model/updated")))]
      (check "listen: connection 2 gets updated" (updated-add-io? n) (json/serialize n)))

    (let [r (ev/timeout 10 (fn [] (t:request c2 "ping" {})))]
      (check "listen: a response still arrives whole after the notifications"
        (and r (= (get r "id") (get c2 :id))) (json/serialize r)))

    (subprocess/kill server)
    (subprocess/wait server)
    (let [out (port/read-all (get server :stdout))]
      (check "listen: the server writes nothing to its own stdout"
        (empty? out) (string out)))

    (println "")
    (println "all semantic tests passed.")))
