// fabric.md §10.1 Rows (cx-platform-fabric#5), the NATS arm (the owner's ruling of 11-01, FABRIC-BAR-1: the rows are
// held to Kafka AND to NATS JetStream on the same shapes; NATS core is a reference line): the clients of the same
// workload as fabric_rows_test.v, speaking the NATS client protocol (text over TCP, as the NATS documentation gives
// it) with no client library, run in a JDK image on the servers' network. Every line is the cx harness's format, so
// fabric_rows_test.v reads every arm with one parser: "PUB <tag> <seq> <t0-ns> <t1-ns>", "ERR <tag> <why> <t0-ns>
// <t1-ns>", "GOT <seq> <tag> <t-ns>", times on the epoch clock. A group is a JetStream stream G<p> (subjects g<p>.>,
// three replicas, file storage), a cx stream the subject g<p>.<stream>; seq is the stream's sequence.
//
//   setup  <servers> <groups> <durable 0|1>
//        create the streams and wait until each has a leader and both followers current; with 1 also the durable
//        consumer "n" on G0 (pull, explicit acks, filter g0.n0, one priority group "g" with the pinned-client policy:
//        one consumer holds the deliveries until it stops pulling, as a Kafka partition's consumer does)
//   leader <servers> <stream>      print the name of the stream's leader
//   load   <servers> <mode> <dir> <k> <mark-at> <stream>:<group> ...
//        mode js: one observer per stream (a JetStream push consumer of the stream's subject from its first entry, no
//        acks; obs<i>.log, obs<i>.started), then one publishing client per stream, each publishing k events one after
//        another, each acknowledged by the stream (stored on a majority of its replicas) before the next, a lost answer
//        or a 503 retried with the same Nats-Msg-Id (de-duplicated by the stream) until 60 s (pub<i>.log); mode core:
//        NATS core (at most once, no stream): the observer a plain subscription, a publish answered by the server's
//        PONG to the PING sent behind it; after the mark-at-th answer of client 0 "1" goes to pub.mark (0: never)
//   sub    <servers> <stream> <n> <deadline-ms> <dir> <name>
//        a puller of the durable "n" in priority group "g", acknowledging every delivery (and waiting for the
//        server's answer) before the next pull (<name>.log, <name>.started once a pull is answered)
import java.io.*;
import java.net.*;
import java.nio.charset.StandardCharsets;
import java.nio.file.*;
import java.time.Instant;
import java.util.*;
import java.util.concurrent.*;
import java.util.concurrent.atomic.*;

public class FabricRowsNats {
    static final boolean DEBUG = System.getenv("FRN_DEBUG") != null; // every protocol line to stderr
    static long now() {
        Instant i = Instant.now();
        return i.getEpochSecond() * 1_000_000_000L + i.getNano();
    }

    static void put(Path p, String s) {
        try {
            Files.writeString(p, s, StandardOpenOption.CREATE, StandardOpenOption.APPEND);
        } catch (Exception e) {
            throw new RuntimeException(e);
        }
    }

    // one delivered message: MSG or HMSG
    static final class Msg {
        String subject, reply, headers;
        byte[] data;
        String text() { return new String(data, StandardCharsets.UTF_8); }
        // "NATS/1.0 503" -> 503, 0 when the header block has no status
        int status() {
            if (headers == null) return 0;
            String first = headers.split("\r\n", 2)[0].trim();
            String[] f = first.split(" ");
            return f.length >= 2 ? Integer.parseInt(f[1]) : 0;
        }
        String header(String name) {
            if (headers == null) return null;
            for (String l : headers.split("\r\n")) {
                int c = l.indexOf(':');
                if (c > 0 && l.substring(0, c).trim().equalsIgnoreCase(name)) return l.substring(c + 1).trim();
            }
            return null;
        }
    }

    // A connection: one socket, a reader thread dispatching by subscription id, requests answered on one inbox
    // subscription. On a lost socket it connects to the next server and subscribes again (pending requests fail and
    // their callers retry).
    static final class Conn {
        final String[] servers;
        int at;
        Socket sock;
        BufferedInputStream in;
        OutputStream out;
        final Object wlock = new Object();
        final Map<Integer, String> subs = new ConcurrentHashMap<>();
        final Map<Integer, String> queues = new ConcurrentHashMap<>();
        final Map<Integer, java.util.function.Consumer<Msg>> handlers = new ConcurrentHashMap<>();
        final Map<String, CompletableFuture<Msg>> pending = new ConcurrentHashMap<>();
        final ConcurrentLinkedQueue<CompletableFuture<Void>> pongs = new ConcurrentLinkedQueue<>();
        final AtomicInteger sid = new AtomicInteger(1);
        final AtomicLong tok = new AtomicLong();
        final String inbox = "_INBOX." + UUID.randomUUID().toString().replace("-", "");
        volatile boolean closed;

        Conn(String serverList) throws Exception {
            servers = serverList.split(",");
            at = new Random().nextInt(servers.length);
            dial();
            int s = sid.getAndIncrement();
            sub0(s, inbox + ".*", null, m -> {
                CompletableFuture<Msg> f = pending.remove(m.subject);
                if (f != null) f.complete(m);
            });
            Thread t = new Thread(this::readLoop);
            t.setDaemon(true);
            t.start();
        }

        void dial() throws Exception {
            Exception last = null;
            for (int i = 0; i < servers.length * 20; i++) {
                String hp = servers[(at + i) % servers.length];
                try {
                    String[] x = hp.split(":");
                    Socket so = new Socket();
                    so.connect(new InetSocketAddress(x[0], Integer.parseInt(x[1])), 2000);
                    so.setTcpNoDelay(true);
                    BufferedInputStream bi = new BufferedInputStream(so.getInputStream(), 1 << 16);
                    String info = line(bi);
                    if (!info.startsWith("INFO")) throw new IOException("no INFO: " + info);
                    OutputStream o = new BufferedOutputStream(so.getOutputStream(), 1 << 16);
                    o.write(("CONNECT {\"verbose\":false,\"pedantic\":false,\"headers\":true,\"no_responders\":true,"
                            + "\"protocol\":1,\"echo\":true,\"lang\":\"java-raw\",\"version\":\"1\"}\r\nPING\r\n")
                            .getBytes(StandardCharsets.UTF_8));
                    o.flush();
                    String l;
                    while (!(l = line(bi)).equals("PONG")) {
                        if (l.startsWith("-ERR")) throw new IOException(l);
                    }
                    synchronized (wlock) {
                        sock = so;
                        in = bi;
                        out = o;
                        at = (at + i) % servers.length;
                        for (Map.Entry<Integer, String> e : subs.entrySet()) {
                            String q = queues.get(e.getKey());
                            out.write(("SUB " + e.getValue() + (q != null ? " " + q : "") + " " + e.getKey() + "\r\n")
                                    .getBytes(StandardCharsets.UTF_8));
                        }
                        out.flush();
                    }
                    return;
                } catch (Exception e) {
                    last = e;
                    Thread.sleep(250);
                }
            }
            throw last;
        }

        static String line(InputStream bi) throws IOException {
            StringBuilder b = new StringBuilder();
            int c;
            while ((c = bi.read()) != -1) {
                if (c == '\r') continue;
                if (c == '\n') return b.toString();
                b.append((char) c);
            }
            throw new EOFException();
        }

        static byte[] exact(InputStream bi, int n) throws IOException {
            byte[] b = new byte[n];
            int o = 0;
            while (o < n) {
                int r = bi.read(b, o, n - o);
                if (r < 0) throw new EOFException();
                o += r;
            }
            return b;
        }

        void readLoop() {
            while (!closed) {
                try {
                    InputStream bi = in;
                    String l = line(bi);
                    if (DEBUG) System.err.println("< " + l);
                    if (l.startsWith("MSG ") || l.startsWith("HMSG ")) {
                        boolean h = l.startsWith("H");
                        String[] f = l.split(" ");
                        Msg m = new Msg();
                        m.subject = f[1];
                        int s = Integer.parseInt(f[2]);
                        int total = Integer.parseInt(f[f.length - 1]);
                        int hdr = h ? Integer.parseInt(f[f.length - 2]) : 0;
                        int fixed = h ? 5 : 4;
                        m.reply = f.length > fixed ? f[3] : null;
                        byte[] all = exact(bi, total);
                        exact(bi, 2);
                        if (h) m.headers = new String(all, 0, hdr, StandardCharsets.UTF_8);
                        m.data = Arrays.copyOfRange(all, hdr, total);
                        java.util.function.Consumer<Msg> fn = handlers.get(s);
                        if (fn != null) fn.accept(m);
                    } else if (l.equals("PING")) {
                        write("PONG\r\n");
                    } else if (l.equals("PONG")) {
                        CompletableFuture<Void> f = pongs.poll();
                        if (f != null) f.complete(null);
                    } else if (l.startsWith("-ERR")) {
                        System.err.println("nats: " + l);
                    }
                } catch (Exception e) {
                    if (closed) return;
                    for (CompletableFuture<Msg> f : pending.values()) f.completeExceptionally(e);
                    pending.clear();
                    CompletableFuture<Void> f;
                    while ((f = pongs.poll()) != null) f.completeExceptionally(e);
                    try {
                        sock.close();
                    } catch (Exception x) {
                    }
                    at = (at + 1) % servers.length;
                    try {
                        dial();
                    } catch (Exception x) {
                        System.err.println("nats: no server: " + x);
                        return;
                    }
                }
            }
        }

        void write(String s) throws IOException {
            write(s.getBytes(StandardCharsets.UTF_8));
        }

        void write(byte[] b) throws IOException {
            if (DEBUG) System.err.println("> " + new String(b, 0, Math.min(b.length, 120), StandardCharsets.UTF_8).replace("\r\n", "|"));
            synchronized (wlock) {
                out.write(b);
                out.flush();
            }
        }

        void sub0(int s, String subject, String queue, java.util.function.Consumer<Msg> fn) throws IOException {
            handlers.put(s, fn);
            subs.put(s, subject);
            if (queue != null) queues.put(s, queue);
            if (out != null) write("SUB " + subject + (queue != null ? " " + queue : "") + " " + s + "\r\n");
        }

        int subscribe(String subject, java.util.function.Consumer<Msg> fn) throws IOException {
            int s = sid.getAndIncrement();
            sub0(s, subject, null, fn);
            return s;
        }

        // a PING and the PONG behind it: every earlier write has reached the server and been processed
        void flush(long timeoutMs) throws Exception {
            CompletableFuture<Void> f = new CompletableFuture<>();
            synchronized (wlock) {
                pongs.add(f);
                out.write("PING\r\n".getBytes(StandardCharsets.UTF_8));
                out.flush();
            }
            f.get(timeoutMs, TimeUnit.MILLISECONDS);
        }

        void publish(String subject, String headers, byte[] data) throws IOException {
            publish(subject, null, headers, data);
        }

        void publish(String subject, String reply, String headers, byte[] data) throws IOException {
            ByteArrayOutputStream b = new ByteArrayOutputStream(data.length + 128);
            String r = reply != null ? " " + reply : "";
            if (headers != null) {
                byte[] hb = headers.getBytes(StandardCharsets.UTF_8);
                b.writeBytes(("HPUB " + subject + r + " " + hb.length + " " + (hb.length + data.length) + "\r\n")
                        .getBytes(StandardCharsets.UTF_8));
                b.writeBytes(hb);
            } else {
                b.writeBytes(("PUB " + subject + r + " " + data.length + "\r\n").getBytes(StandardCharsets.UTF_8));
            }
            b.writeBytes(data);
            b.writeBytes("\r\n".getBytes(StandardCharsets.UTF_8));
            write(b.toByteArray());
        }

        Msg request(String subject, String headers, byte[] data, long timeoutMs) throws Exception {
            String reply = inbox + "." + tok.incrementAndGet();
            CompletableFuture<Msg> f = new CompletableFuture<>();
            pending.put(reply, f);
            try {
                publish(subject, reply, headers, data);
                return f.get(timeoutMs, TimeUnit.MILLISECONDS);
            } finally {
                pending.remove(reply);
            }
        }

        Msg request(String subject, String json, long timeoutMs) throws Exception {
            return request(subject, null, json.getBytes(StandardCharsets.UTF_8), timeoutMs);
        }

        void close() {
            closed = true;
            try {
                sock.close();
            } catch (Exception e) {
            }
        }
    }

    public static void main(String[] a) throws Exception {
        switch (a[0]) {
            case "setup" -> setup(a);
            case "leader" -> System.out.println(leader(new Conn(a[1]), a[2]));
            case "load" -> load(a);
            case "sub" -> sub(a);
            default -> throw new IllegalArgumentException(a[0]);
        }
        System.exit(0);
    }

    static String jstr(String json, String key) {
        int i = json.indexOf("\"" + key + "\":\"");
        if (i < 0) return null;
        int s = i + key.length() + 4;
        return json.substring(s, json.indexOf('"', s));
    }

    static String leader(Conn c, String stream) throws Exception {
        String j = c.request("$JS.API.STREAM.INFO." + stream, "", 5000).text();
        int i = j.indexOf("\"cluster\":");
        return i < 0 ? "" : Optional.ofNullable(jstr(j.substring(i), "leader")).orElse("");
    }

    // every replica of the stream current: three "current":true in its cluster block
    static boolean inSync(Conn c, String stream) throws Exception {
        String j = c.request("$JS.API.STREAM.INFO." + stream, "", 5000).text();
        int i = j.indexOf("\"cluster\":");
        if (i < 0 || jstr(j.substring(i), "leader") == null) return false;
        String cl = j.substring(i);
        int n = 0, p = 0;
        while ((p = cl.indexOf("\"current\":true", p)) >= 0) {
            n++;
            p++;
        }
        return n >= 2;
    }

    static void setup(String[] a) throws Exception {
        int groups = Integer.parseInt(a[2]);
        boolean durable = a[3].equals("1");
        Conn c = new Conn(a[1]);
        for (int g = 0; g < groups; g++) {
            String cfg = "{\"name\":\"G" + g + "\",\"subjects\":[\"g" + g + ".>\"],\"num_replicas\":3,"
                    + "\"storage\":\"file\",\"retention\":\"limits\",\"discard\":\"old\"}";
            String err = "";
            boolean ok = false;
            for (int t = 0; t < 60 && !ok; t++) {
                try {
                    String r = c.request("$JS.API.STREAM.CREATE.G" + g, cfg, 10000).text();
                    ok = !r.contains("\"error\"");
                    err = r;
                } catch (Exception e) {
                    err = e.toString();
                }
                if (!ok) Thread.sleep(1000);
            }
            if (!ok) {
                System.out.println("stream G" + g + " not created: " + err);
                System.exit(2);
            }
        }
        for (int g = 0; g < groups; g++) {
            boolean ok = false;
            for (int t = 0; t < 120 && !ok; t++) {
                try {
                    ok = inSync(c, "G" + g);
                } catch (Exception e) {
                }
                if (!ok) Thread.sleep(500);
            }
            if (!ok) {
                System.out.println("stream G" + g + " did not come in sync");
                System.exit(3);
            }
        }
        if (durable) {
            String cfg = "{\"stream_name\":\"G0\",\"config\":{\"durable_name\":\"n\",\"ack_policy\":\"explicit\","
                    + "\"deliver_policy\":\"all\",\"filter_subject\":\"g0.n0\",\"max_ack_pending\":1,"
                    + "\"priority_policy\":\"pinned_client\",\"priority_groups\":[\"g\"]}}";
            String r = c.request("$JS.API.CONSUMER.CREATE.G0.n", cfg, 10000).text();
            if (r.contains("\"error\"")) {
                System.out.println("consumer n not created: " + r);
                System.exit(4);
            }
            System.out.println("consumer " + r.replaceAll("\\s+", " "));
        }
        System.out.println("ok");
    }

    // an ephemeral ordered push consumer of the subject from sequence `from`, delivering to <inbox>.obs.<gen>
    static boolean obsCreate(Conn co, int group, String subject, int gen, long from) throws Exception {
        String cfg = "{\"stream_name\":\"G" + group + "\",\"config\":{\"deliver_subject\":\"" + co.inbox + ".obs." + gen
                + "\",\"deliver_policy\":\"by_start_sequence\",\"opt_start_seq\":" + from
                + ",\"ack_policy\":\"none\",\"filter_subject\":\"" + subject + "\",\"flow_control\":true,"
                + "\"idle_heartbeat\":1000000000,\"inactive_threshold\":30000000000,\"mem_storage\":true,"
                + "\"num_replicas\":1}}";
        try {
            String r = co.request("$JS.API.CONSUMER.CREATE.G" + group, cfg, 5000).text();
            if (DEBUG) System.err.println("obs create " + gen + " from " + from + ": " + r);
            return !r.contains("\"error\"");
        } catch (Exception e) {
            return false;
        }
    }

    static void load(String[] a) throws Exception {
        String servers = a[1];
        boolean js = a[2].equals("js");
        Path dir = Path.of(a[3]);
        int k = Integer.parseInt(a[4]), markAt = Integer.parseInt(a[5]);
        int n = a.length - 6;
        String[] streams = new String[n];
        int[] groups = new int[n];
        for (int i = 0; i < n; i++) {
            String[] sp = a[6 + i].split(":");
            streams[i] = sp[0];
            groups[i] = Integer.parseInt(sp[1]);
        }
        ExecutorService ex = Executors.newCachedThreadPool();
        List<Future<?>> obs = new ArrayList<>();
        CountDownLatch attached = new CountDownLatch(n);
        for (int i = 0; i < n; i++) {
            final int c = i;
            final String subject = "g" + groups[c] + "." + streams[c];
            obs.add(ex.submit(() -> {
                Conn co = new Conn(servers);
                StringBuilder out = new StringBuilder();
                AtomicInteger got = new AtomicInteger();
                AtomicLong last = new AtomicLong(System.nanoTime());   // the last entry (ends the observer at 60 s)
                AtomicLong alive = new AtomicLong(System.nanoTime());  // the last entry or heartbeat
                AtomicLong lastSeq = new AtomicLong(0), lastCseq = new AtomicLong(0);
                AtomicInteger gen = new AtomicInteger(0);
                AtomicBoolean reset = new AtomicBoolean(false);
                Set<Long> seen = ConcurrentHashMap.newKeySet();
                AtomicInteger coreSeq = new AtomicInteger();
                // js: an ordered consumer, as NATS's own clients read a stream — an ephemeral push consumer from the
                // next sequence, heartbeats every second; a gap in its consumer sequence or 3 s without a heartbeat
                // (its server gone) and a new one starts from the last sequence seen + 1. An entry is written once.
                // a JetStream delivery carries the entry's own subject; the generation is the subscription's
                java.util.function.IntFunction<java.util.function.Consumer<Msg>> onMsg = mg -> m -> {
                    long t = now();
                    if (js) {
                        if (mg != gen.get()) return;
                        alive.set(System.nanoTime());
                        if (m.status() != 0) {
                            if (m.reply != null) {
                                try {
                                    co.publish(m.reply, null, new byte[0]); // flow control answered
                                } catch (Exception e) {
                                }
                            }
                            return;
                        }
                        // $JS.ACK.<stream>.<consumer>.<delivered>.<sseq>.<cseq>... (v1) or with domain and account
                        // hash ahead (v2)
                        String[] f = m.reply.split("\\.");
                        long seq = Long.parseLong(f.length == 9 ? f[5] : f[7]);
                        long cseq = Long.parseLong(f.length == 9 ? f[6] : f[8]);
                        if (cseq != lastCseq.get() + 1) {
                            reset.set(true);
                            return;
                        }
                        lastCseq.set(cseq);
                        if (!seen.add(seq)) return;
                        lastSeq.set(Math.max(lastSeq.get(), seq));
                        synchronized (out) {
                            out.append("GOT ").append(seq).append(' ').append(m.text()).append(' ').append(t).append('\n');
                        }
                    } else {
                        if (m.status() != 0) return;
                        synchronized (out) {
                            out.append("GOT ").append(coreSeq.incrementAndGet()).append(' ').append(m.text()).append(' ')
                                    .append(t).append('\n');
                        }
                    }
                    got.incrementAndGet();
                    last.set(System.nanoTime());
                };
                co.subscribe(js ? co.inbox + ".obs.0" : subject, onMsg.apply(0));
                if (js) {
                    while (!obsCreate(co, groups[c], subject, gen.get(), 1)) Thread.sleep(250);
                } else {
                    co.flush(5000);
                }
                put(dir.resolve("obs" + c + ".started"), "1");
                attached.countDown();
                last.set(System.nanoTime());
                alive.set(System.nanoTime());
                while (got.get() < k && System.nanoTime() - last.get() < 60_000_000_000L) {
                    Thread.sleep(20);
                    if (js && (reset.get() || System.nanoTime() - alive.get() > 3_000_000_000L)) {
                        int g = gen.incrementAndGet();
                        co.subscribe(co.inbox + ".obs." + g, onMsg.apply(g));
                        lastCseq.set(0);
                        reset.set(false);
                        alive.set(System.nanoTime());
                        try {
                            obsCreate(co, groups[c], subject, g, lastSeq.get() + 1);
                        } catch (Exception e) {
                        }
                    }
                }
                synchronized (out) {
                    put(dir.resolve("obs" + c + ".log"), out.toString());
                }
                co.close();
                return null;
            }));
        }
        attached.await();
        List<Future<?>> pubs = new ArrayList<>();
        for (int i = 0; i < n; i++) {
            final int c = i;
            final String subject = "g" + groups[c] + "." + streams[c];
            pubs.add(ex.submit(() -> {
                Conn pr = new Conn(servers);
                StringBuilder out = new StringBuilder();
                for (int e = 1; e <= k; e++) {
                    String tag = "c" + c + "e" + e;
                    byte[] data = tag.getBytes(StandardCharsets.UTF_8);
                    long t0 = now();
                    if (!js) {
                        try {
                            pr.publish(subject, null, data);
                            pr.flush(5000);
                            out.append("PUB ").append(tag).append(' ').append(e).append(' ').append(t0).append(' ')
                                    .append(now()).append('\n');
                        } catch (Exception x) {
                            out.append("ERR ").append(tag).append(' ').append(x.getClass().getSimpleName()).append(' ')
                                    .append(t0).append(' ').append(now()).append('\n');
                        }
                    } else {
                        String why = "timeout";
                        long seq = -1;
                        String hdr = "NATS/1.0\r\nNats-Msg-Id: " + tag + "\r\nNats-Expected-Stream: G" + groups[c] + "\r\n\r\n";
                        while (now() - t0 < 60_000_000_000L) {
                            try {
                                Msg m = pr.request(subject, hdr, data, 2000);
                                if (m.status() == 503) {
                                    why = "no-responders";
                                    Thread.sleep(100);
                                    continue;
                                }
                                String r = m.text();
                                if (r.contains("\"error\"")) {
                                    why = "js-error";
                                    Thread.sleep(100);
                                    continue;
                                }
                                String s = r.replaceAll(".*\"seq\":(\\d+).*", "$1");
                                seq = Long.parseLong(s.trim());
                                break;
                            } catch (TimeoutException x) {
                                why = "timeout";
                            } catch (Exception x) {
                                why = x.getClass().getSimpleName();
                                Thread.sleep(100);
                            }
                        }
                        long t1 = now();
                        if (seq >= 0) {
                            out.append("PUB ").append(tag).append(' ').append(seq).append(' ').append(t0).append(' ')
                                    .append(t1).append('\n');
                        } else {
                            out.append("ERR ").append(tag).append(' ').append(why).append(' ').append(t0).append(' ')
                                    .append(t1).append('\n');
                        }
                    }
                    if (c == 0 && e == markAt) put(dir.resolve("pub.mark"), "1");
                }
                put(dir.resolve("pub" + c + ".log"), out.toString());
                pr.close();
                return null;
            }));
        }
        for (Future<?> f : pubs) f.get();
        for (Future<?> f : obs) f.get();
        ex.shutdown();
    }

    static void sub(String[] a) throws Exception {
        String servers = a[1], stream = a[2];
        int n = Integer.parseInt(a[3]);
        long deadline = Long.parseLong(a[4]) * 1_000_000L;
        Path dir = Path.of(a[5]);
        String name = a[6];
        Path log = dir.resolve(name + ".log");
        Conn co = new Conn(servers);
        // a pulled entry arrives under its own subject, not the request's reply subject: the pulls get their own
        // subscription and its deliveries a queue
        BlockingQueue<Msg> q = new LinkedBlockingQueue<>();
        String pull = "_PULL." + UUID.randomUUID().toString().replace("-", "");
        co.subscribe(pull, q::add);
        String pin = null;
        int got = 0;
        boolean began = false, started = false;
        long last = System.nanoTime();
        long t00 = System.nanoTime();
        while (got < n && (!began || System.nanoTime() - last < deadline)) {
            if (!began && System.nanoTime() - t00 > 300_000_000_000L) break;
            String req = "{\"batch\":1,\"expires\":1000000000,\"group\":\"g\"" + (pin != null ? ",\"id\":\"" + pin + "\"" : "") + "}";
            q.clear();
            co.publish("$JS.API.CONSUMER.MSG.NEXT.G0.n", pull, null, req.getBytes(StandardCharsets.UTF_8));
            Msg m = q.poll(3000, TimeUnit.MILLISECONDS);
            if (m == null) continue;
            int st = m.status();
            if (st != 0) {
                if (!started && (st == 404 || st == 408 || st == 423)) {
                    put(dir.resolve(name + ".started"), "1");
                    started = true;
                }
                if (st == 423) pin = null; // another client holds the pin
                continue;
            }
            long t = now();
            if (!started) {
                put(dir.resolve(name + ".started"), "1");
                started = true;
            }
            String p = m.header("Nats-Pin-Id");
            if (p != null) pin = p;
            if (!m.subject.equals("g0." + stream)) continue;
            String[] f = m.reply.split("\\.");
            long seq = Long.parseLong(f.length == 9 ? f[5] : f[7]);
            put(log, "GOT " + seq + " " + m.text() + " " + t + "\n");
            try {
                co.request(m.reply, "+ACK", 5000); // acknowledged and answered before the next pull
            } catch (Exception e) {
            }
            got++;
            began = true;
            last = System.nanoTime();
        }
        co.close();
    }
}
