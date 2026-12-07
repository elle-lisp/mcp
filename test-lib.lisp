(elle/epoch 22)
;; test-lib.lisp — what the MCP tests share: the elle binary under test,
;; paths in this repository, a check that stops a test at its first failure,
;; and a JSON-RPC client over a server's stdio or a socket.
;;
;; Usage:
;;   (def t ((import "./test-lib")))
;;   (with-temp-dir dir
;;     (let [server (t:start-server (path/join dir "store"))
;;           c (t:client (get server :stdin) (get server :stdout))]
;;       (t:initialize c)
;;       (t:check "ping answers" (get (t:request c "ping" {}) "result") "no result")
;;       (subprocess/kill server)))

(fn []
  (def here (path/parent (get (meta/location) :file)))

  (defn path-of [name]
    "The absolute path of NAME in this repository."
    (path/join here name))

  (defn elle-bin []
    "The elle binary under test: the test's one argument, or elle on the
     PATH. A path is made absolute, since the server runs in this
     repository's directory."
    (let [args (sys/args)
          bin (if (empty? args) "elle" (first args))]
      (if (string/contains? bin "/") (path/absolute bin) bin)))

  (defn check [name ok? msg]
    "Print PASS for a true OK?; print FAIL with MSG and stop the test otherwise."
    (if ok?
      (println "  PASS  " name)
      (begin
        (println "  FAIL  " name " — " msg)
        (error {:error :test-failure :message (string name ": " msg)}))))

  (defn start-server-in [cwd store & flags]
    "Start mcp-server.lisp in directory CWD on STORE, with FLAGS before the
     store. Its stderr is the test's own."
    (subprocess/exec (elle-bin)
                     [(path-of "mcp-server.lisp") ...flags "--" store]
                     {:cwd cwd :stderr :inherit}))

  (defn start-server [store & flags]
    "Start mcp-server.lisp in this repository's directory on STORE, with
     FLAGS before the store."
    (start-server-in here store ...flags))

  (defn wait-for-path [path seconds]
    "Poll until PATH exists, for at most SECONDS. Answers whether it does."
    (var left (* seconds 10))
    (while (and (> left 0) (not (path/exists? path)))
      (ev/sleep 0.1)
      (assign left (- left 1)))
    (path/exists? path))

  ;; ── JSON-RPC client ─────────────────────────────────────────────────────

  (defn client [in out]
    "A client that writes requests to port IN and reads messages from port
     OUT. A notification read while it waits for a response is kept."
    @{:in in :out out :id 0 :pending @[]})

  (defn connect [sock]
    "A client over a new connection to the unix socket SOCK. Tries for up
     to 10 seconds while the server does not accept yet; answers nil if it
     never does."
    (block :connected
      (repeat 100
        (let [[ok? p] (protect (unix/connect sock))]
          (when ok? (break :connected (client p p))))
        (ev/sleep 0.1))
      nil))

  (defn send [c msg]
    "Write MSG as one line."
    (port/write (get c :in) (string (json/serialize msg) "\n"))
    (port/flush (get c :in)))

  (defn read-message [c]
    "The next message from the server."
    (let [line (port/read-line (get c :out))]
      (when (nil? line)
        (error {:error :eof :message "the server closed its output"}))
      (json/parse line)))

  (defn recv-response [c id]
    "Read until the response to ID arrives, keeping each notification. An
     ID of nil waits for an error answered to a request the server could
     not read."
    (block :found
      (forever
        (let [msg (read-message c)]
          (cond
            (get msg "method")   (push (get c :pending) msg)
            (= (get msg "id") id) (break :found msg))))))

  (defn recv-notification [c method]
    "The first notification of METHOD, kept or yet to come."
    (let [pending (get c :pending)
          i (find-index (fn [m] (= (get m "method") method)) pending)]
      (if i
        (let [m (get pending i)]
          (remove pending i)
          m)
        (block :found
          (forever
            (let [msg (read-message c)]
              (if (= (get msg "method") method)
                (break :found msg)
                (push pending msg))))))))

  (defn request [c method params]
    "Send a request with the next id; answer its response."
    (let [id (inc (get c :id))]
      (put c :id id)
      (send c {:jsonrpc "2.0" :id id :method method :params params})
      (recv-response c id)))

  (defn notify [c method]
    "Send a notification, which has no response."
    (send c {:jsonrpc "2.0" :method method}))

  (defn initialize [c]
    "The initialize handshake. Answers the initialize response."
    (let [r (request c "initialize" {:protocolVersion "2025-03-26"
                                     :capabilities {}
                                     :clientInfo {:name "elle-mcp-test" :version "0.1"}})]
      (notify c "notifications/initialized")
      r))

  (defn call-tool [c name args]
    "Call tool NAME with ARGS; answer the response."
    (request c "tools/call" {:name name :arguments args}))

  (defn tool-text [response]
    "The text of a tool response's first content item."
    (get (get (get (get response "result") "content") 0) "text"))

  (defn tool-error? [response]
    "Whether a tool response is marked as an error."
    (= true (get (get response "result") "isError")))

  (defn tool-json [response]
    "A tool response's text, parsed as JSON."
    (json/parse (tool-text response)))

  {:path-of path-of :elle-bin elle-bin :check check
   :start-server start-server :start-server-in start-server-in
   :wait-for-path wait-for-path :client client :connect connect :send send
   :recv-response recv-response :recv-notification recv-notification
   :request request :notify notify :initialize initialize
   :call-tool call-tool :tool-text tool-text :tool-error? tool-error?
   :tool-json tool-json})
