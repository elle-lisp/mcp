#!/usr/bin/env elle
(elle/epoch 22)
;; test-mcp.lisp — integration test for mcp-server.lisp: the protocol, the
;; graph tools, the test records, and the socket transport.
;;
;; Starts the server on a fresh store, checks that initialize does not wait
;; for the graph to load, that the startup graph holds Elle primitives, and
;; that user data loads, answers queries and goes again. Then it records a
;; test run and reads it back, and serves two clients over a unix socket.
;;
;; Usage:
;;   elle test-mcp.lisp                          # elle on the PATH
;;   elle test-mcp.lisp ../target/release/elle

(def t ((import "./test-lib")))
(def check t:check)

(println "── MCP server integration test ──")
(println "  elle-bin:  " (t:elle-bin))

(defn count-of [text]
  "The integer in the first row of a COUNT query's JSON answer, or nil."
  (let [[ok? rows] (protect (json/parse text))]
    (when (and ok? (array? rows) (not (empty? rows)))
      (parse-int (get (get (first rows) "n") 1)))))

(defn head-of [text]
  "At most the first 200 characters of TEXT, for a failure message."
  (slice text 0 (min 200 (length text))))

(with-temp-dir dir
  (def server (t:start-server (path/join dir "store")))
  (def c (t:client (get server :stdin) (get server :stdout)))

  (defer (subprocess/kill server)

    ;; ── handshake ──────────────────────────────────────────────────────
    (let [r (ev/timeout 10 (fn [] (t:initialize c)))]
      (check "initialize: answers within 10 seconds" (not (nil? r))
        "the graph load blocks startup")
      (check "initialize: server name is elle-mcp"
        (= (get (get (get r "result") "serverInfo") "name") "elle-mcp")
        (json/serialize r)))

    (let [tools (get (get (t:request c "tools/list" {}) "result") "tools")
          test-run (find (fn [tool] (= (get tool "name") "test_run")) tools)
          props (get (get test-run "inputSchema") "properties")]
      (check "tools/list: exposes 21 tools" (= (length tools) 21)
        (string "got " (length tools)))
      (check "tools/list: test_run takes the elle binary"
        (not (nil? (get props "elle")))
        (json/serialize props)))

    (check "ping: answers"
      (not (nil? (get (t:request c "ping" {}) "result"))) "no result")

    (check "population: the notification arrives"
      (not (nil? (t:recv-notification c "notifications/model/populated")))
      "never arrived")

    ;; ── graph tools ────────────────────────────────────────────────────
    (def primitive-count
      "SELECT (COUNT(?p) AS ?n) WHERE { ?p a <urn:elle:Primitive> }")

    (let [n (count-of (t:tool-text (t:call-tool c "sparql_query" {:query primitive-count})))]
      (check "startup: elle primitives are in the graph" (and n (> n 100))
        (string "count: " n)))

    (let [r (t:call-tool c "load_rdf"
              {:data (string "<http://test/alice> <http://test/name> \"Alice\" .\n"
                             "<http://test/bob> <http://test/name> \"Bob\" .\n")
               :format "ntriples"})]
      (check "load_rdf: succeeds" (string/contains? (t:tool-text r) "successfully")
        (t:tool-text r)))

    (let [text (t:tool-text (t:call-tool c "sparql_query"
                 {:query "SELECT ?name WHERE { ?p <http://test/name> ?name } ORDER BY ?name"}))]
      (check "sparql_query: Alice is present" (string/contains? text "Alice") text)
      (check "sparql_query: Bob is present" (string/contains? text "Bob") text))

    (let [r (t:call-tool c "sparql_query"
              {:query "ASK { <http://test/alice> <http://test/name> \"Alice\" }"})]
      (check "sparql_query: ASK answers true" (= (t:tool-text r) "true") (t:tool-text r)))

    (let [r (t:call-tool c "sparql_update" {:update "DELETE WHERE { ?s <http://test/name> ?o }"})]
      (check "sparql_update: succeeds" (string/contains? (t:tool-text r) "successfully")
        (t:tool-text r)))

    (let [text (t:tool-text (t:call-tool c "sparql_query"
                 {:query "SELECT ?name WHERE { ?p <http://test/name> ?name }"}))]
      (check "sparql_update: the user triples are gone"
        (not (or (string/contains? text "Alice") (string/contains? text "Bob")))
        text))

    (let [n (count-of (t:tool-text (t:call-tool c "sparql_query" {:query primitive-count})))]
      (check "sparql_update: the startup graph stays" (and n (> n 100))
        (string "count: " n)))

    (let [text (t:tool-text (t:call-tool c "dump_rdf" {:format "ntriples"}))]
      (check "dump_rdf: serializes the primitives"
        (string/contains? text "<urn:elle:Primitive>") (head-of text)))

    ;; ── errors ─────────────────────────────────────────────────────────
    (let [r (t:request c "bogus/method" {})]
      (check "unknown method: a JSON-RPC error" (not (nil? (get r "error")))
        (json/serialize r)))

    (let [text (t:tool-text (t:call-tool c "sparql_query" {:query "THIS IS NOT VALID SPARQL"}))]
      (check "sparql_query: an error names the cause"
        (and (string/contains? text "SPARQL error") (not (string/contains? text "nil")))
        text))

    (let [r (t:call-tool c "verify_invariants" {:path "/nonexistent/invariants.lisp"})]
      (check "verify_invariants: a missing file is an error that names it"
        (and (t:tool-error? r)
             (string/contains? (t:tool-text r) "/nonexistent/invariants.lisp"))
        (t:tool-text r)))

    (port/write (get c :in) "this is not json\n")
    (port/flush (get c :in))
    (let [r (t:recv-response c nil)]
      (check "parse error: answered with -32700"
        (= (get (get r "error") "code") -32700) (json/serialize r)))
    (check "parse error: the server still answers"
      (not (nil? (get (t:request c "ping" {}) "result"))) "no answer after a parse error")

    (let [r (ev/timeout 5 (fn [] (t:request c "ping" {})))]
      (check "flush: a response arrives at once" (not (nil? r))
        "no response within 5 seconds"))

    (t:send c {:jsonrpc "2.0" :id 1001 :method "ping" :params {}})
    (t:send c {:jsonrpc "2.0" :id 1002 :method "ping" :params {}})
    (let [r (ev/timeout 10 (fn [] (t:recv-response c 1001) (t:recv-response c 1002)))]
      (check "pipelined requests: both answered" (not (nil? r))
        "not both within 10 seconds"))

    ;; ── test records ───────────────────────────────────────────────────
    (let [r (t:tool-json (t:call-tool c "test_status" {}))]
      (check "test_status: names the HEAD commit"
        (= (length (get r "sha")) 40) (json/serialize r))
      (check "test_status: no record yet"
        (= (get r "results") "no test records found") (json/serialize r)))

    (let [r (t:tool-json (t:call-tool c "test_gate" {}))]
      (check "test_gate: not ready without a record"
        (and (= (get r "ready") false)
             (= (get r "reason") "no test record for this SHA"))
        (json/serialize r)))

    (let [r (t:call-tool c "test_run" {:mode "single" :path "fixtures/ok.lisp"
                                       :elle (t:elle-bin) :jit "off"})]
      (check "test_run single: a passing file passes"
        (and (not (t:tool-error? r))
             (let [result (t:tool-json r)]
               (and (= (get result "passed") true) (= (get result "failed-count") 0))))
        (t:tool-text r)))

    (let [r (t:call-tool c "test_status" {:mode "single"})]
      (check "test_status: reads the run back"
        (and (not (t:tool-error? r))
             (let [row (first (get (t:tool-json r) "results"))]
               (and (= (get row "mode") "single") (= (get row "passed") true)
                    (= (get row "failed_count") 0))))
        (t:tool-text r)))

    (let [r (t:call-tool c "test_history" {})]
      (check "test_history: lists the run"
        (and (not (t:tool-error? r))
             (let [rows (t:tool-json r)]
               (and (array? rows) (= (get (first rows) "mode") "single"))))
        (t:tool-text r)))

    (let [r (t:call-tool c "test_run" {:mode "smoke" :jit "off"})]
      (check "test_run smoke: jit is refused" (t:tool-error? r) (t:tool-text r)))

    (let [r (t:call-tool c "test_run" {:mode "test" :elle "elle"})]
      (check "test_run test: elle is refused" (t:tool-error? r) (t:tool-text r)))

    (let [r (t:call-tool c "push_ready" {:branch "elle-mcp-test-no-such-branch"})]
      (check "push_ready: blocked without a test record"
        (and (t:tool-error? r) (string/contains? (t:tool-text r) "push blocked"))
        (t:tool-text r)))

    (println "")
    (println "stdio tests passed.")))

;; ── listen mode: one server, several clients over a unix socket ─────────

(println "")
(println "── listen mode ──")

(defn connect [sock]
  "A client over a new connection to SOCK."
  (let [p (unix/connect sock)]
    (t:client p p)))

(with-temp-dir dir
  (def sock (path/join dir "mcp.sock"))
  (file/write sock "a stale file where the socket goes")
  (def server (t:start-server (path/join dir "store") "--listen" (string "unix://" sock)))

  (defer (subprocess/kill server)
    (check "listen: a stale socket path is replaced"
      (block :bound
        (repeat 100
          (when (first (protect (port/close (unix/connect sock))))
            (break :bound true))
          (ev/sleep 0.1))
        false)
      "the server never accepted a connection")

    (let [c1 (connect sock)
          c2 (connect sock)]

      (let [r (ev/timeout 10 (fn [] (t:initialize c1)))]
        (check "listen: initialize answered on connection 1" (not (nil? r))
          "no response on connection 1"))

      (let [r (ev/timeout 10 (fn [] (t:request c2 "ping" {})))]
        (check "listen: ping answered on connection 2" (not (nil? r))
          "no response on connection 2"))

      (t:send c1 {:jsonrpc "2.0" :id 3 :method "ping" :params {}})
      (t:send c2 {:jsonrpc "2.0" :id 4 :method "ping" :params {}})
      (let [r (ev/timeout 10 (fn []
                (and (= (get (t:recv-response c1 3) "id") 3)
                     (= (get (t:recv-response c2 4) "id") 4))))]
        (check "listen: each answer comes back on the connection that asked"
          (= r true) "answers crossed connections or did not arrive"))

      (port/close (get c1 :in))
      (let [r (ev/timeout 10 (fn [] (t:request c2 "ping" {})))]
        (check "listen: the server survives a client closing" (not (nil? r))
          "connection 2 got no answer after connection 1 closed"))
      (port/close (get c2 :in)))

    (println "")
    (println "all MCP tests passed.")))
