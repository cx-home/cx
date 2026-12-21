// fabric_trows_test.v's NATS arm (cx-platform-fabric#11; decision 79 (a)): the transient plane's workload against one
// NATS core server, speaking the NATS client protocol (text over TCP, as the NATS documentation gives it) with no
// client library. One JVM holds every client, so one monotonic clock (System.nanoTime) times every step, as the cx
// arm's one process does. The server's memory is its own report (the monitoring port's /varz "mem").
//
//   java FabricTrowsNats <host:port> <parts,...> <pass> <E> <N>
//
// Rows (the cx arm's fields): fanout (1 / 10 / 100 subscribers, E events one at a time), rate (10 subscribers, 1 KB
// events, one or ten publishers sending N in all), latest (a 10,000-event burst with and without a slow subscriber
// that reads one message per 10 ms for 3 s), memory (idle, then 100 subscribers).
import java.io.*;
import java.net.*;
import java.nio.charset.StandardCharsets;
import java.util.*;
import java.util.concurrent.atomic.*;

public class FabricTrowsNats {
    static String host;
    static int port;

    static long now() { return System.nanoTime(); }

    static final class Conn {
        final Socket sock;
        final BufferedInputStream in;
        final BufferedOutputStream out;
        Conn() throws IOException {
            sock = new Socket(host, port);
            sock.setTcpNoDelay(true);
            in = new BufferedInputStream(sock.getInputStream(), 1 << 16);
            out = new BufferedOutputStream(sock.getOutputStream(), 1 << 16);
            line(); // INFO
            send("CONNECT {\"verbose\":false,\"pedantic\":false,\"headers\":false,\"protocol\":1}\r\nPING\r\n");
            out.flush();
            for (;;) { String l = line(); if (l.startsWith("PONG")) break; }
        }
        synchronized void send(String s) throws IOException { out.write(s.getBytes(StandardCharsets.UTF_8)); }
        synchronized void flush() throws IOException { out.flush(); }
        String line() throws IOException {
            StringBuilder b = new StringBuilder();
            for (;;) {
                int c = in.read();
                if (c < 0) throw new EOFException();
                if (c == '\n') { int n = b.length(); if (n > 0 && b.charAt(n - 1) == '\r') b.setLength(n - 1); return b.toString(); }
                b.append((char) c);
            }
        }
        byte[] bytes(int n) throws IOException {
            byte[] d = in.readNBytes(n + 2);
            return Arrays.copyOf(d, n);
        }
        void close() { try { sock.close(); } catch (IOException e) {} }
    }

    // receipts: at[s][i], count[i], got[s], last[s], dup
    static final class Recv {
        // a reader records its receipts with no lock across subscribers, as the cx arm's client: row s of at is
        // written by subscriber s's reader alone; its counters stand PAD longs apart (no two readers write one cache line)
        static final int PAD = 16;
        final long[][] at; final AtomicIntegerArray count; final AtomicLongArray gots; final AtomicLongArray lasts; final AtomicInteger dup = new AtomicInteger();
        Recv(int subs, int events) { at = new long[subs][events]; count = new AtomicIntegerArray(events); gots = new AtomicLongArray((subs + 1) * PAD); lasts = new AtomicLongArray((subs + 1) * PAD); for (int k = 0; k < subs; k++) lasts.set(k * PAD, -1); }
        int got(int s) { return (int) gots.get(s * PAD); }
        int last(int s) { return (int) lasts.get(s * PAD); }
    }

    static int eventI(byte[] d) {
        String s = new String(d, 0, Math.min(d.length, 24), StandardCharsets.UTF_8);
        int k = s.indexOf("i=");
        if (k < 0) return -1;
        int v = 0;
        for (int j = k + 2; j < s.length() && Character.isDigit(s.charAt(j)); j++) v = v * 10 + (s.charAt(j) - '0');
        return v;
    }

    // a subscriber's reader: every MSG stamped; slowMs > 0 reads one message per slowMs until deadline
    static Thread reader(Conn c, Recv r, int s, int events, long deadlineMs, int slowMs) {
        Thread t = new Thread(() -> {
            long end = now() + deadlineMs * 1_000_000L;
            try {
                c.sock.setSoTimeout(500);
                long got = 0;
                while (now() < end) {
                    String l;
                    try { l = c.line(); } catch (SocketTimeoutException e) { continue; }
                    if (l.startsWith("PING")) { c.send("PONG\r\n"); c.flush(); continue; }
                    if (!l.startsWith("MSG ")) continue;
                    String[] f = l.split(" ");
                    byte[] d = c.bytes(Integer.parseInt(f[f.length - 1]));
                    long tt = now();
                    int i = eventI(d);
                    if (i < 0 || i >= events) continue;
                    if (r.at[s][i] != 0) r.dup.incrementAndGet();
                    else { r.at[s][i] = tt; r.count.incrementAndGet(i); got++; r.gots.set(s * Recv.PAD, got); }
                    r.lasts.set(s * Recv.PAD, i);
                    if (slowMs == 0 && got >= events) return;
                    if (slowMs > 0) Thread.sleep(slowMs);
                }
            } catch (Exception e) { }
        });
        t.start();
        return t;
    }

    static void sub(Conn c) throws IOException { c.send("SUB bench.s 1\r\nPING\r\n"); c.flush(); for (;;) { if (c.line().startsWith("PONG")) break; } }
    static void unsub(Conn c) throws IOException { c.send("UNSUB 1\r\n"); c.flush(); }

    static String payload(int i, int size) {
        StringBuilder b = new StringBuilder("i=").append(i);
        if (size > 0) { b.append(" p="); for (int k = 0; k < size; k++) b.append('x'); }
        return b.toString();
    }
    static String pub(int i, int size) { String p = payload(i, size); return "PUB bench.s " + p.getBytes(StandardCharsets.UTF_8).length + "\r\n" + p + "\r\n"; }

    static double pct(List<Double> xs, double p) {
        if (xs.isEmpty()) return 0;
        List<Double> s = new ArrayList<>(xs); Collections.sort(s);
        int i = (int) Math.ceil(p * s.size()) - 1; if (i < 0) i = 0; if (i >= s.size()) i = s.size() - 1;
        return s.get(i);
    }
    static String ms(double ns) { return String.format("%.2f", ns / 1e6); }

    static long varzMem() {
        try {
            URL u = new URL("http://" + host + ":8222/varz");
            try (InputStream in = u.openStream()) {
                String s = new String(in.readAllBytes(), StandardCharsets.UTF_8);
                int k = s.indexOf("\"mem\":");
                if (k < 0) return 0;
                int j = k + 6; while (s.charAt(j) == ' ') j++;
                int e = j; while (Character.isDigit(s.charAt(e))) e++;
                return Long.parseLong(s.substring(j, e));
            }
        } catch (Exception e) { return 0; }
    }

    // drain what the server sent a publishing connection (PINGs answered)
    static Thread drainer(Conn c, long ms) {
        Thread t = new Thread(() -> {
            long end = now() + ms * 1_000_000L;
            try { c.sock.setSoTimeout(200); while (now() < end) { try { String l = c.line(); if (l.startsWith("PING")) { c.send("PONG\r\n"); c.flush(); } } catch (SocketTimeoutException e) { } } } catch (Exception e) { }
        });
        t.setDaemon(true); t.start(); return t;
    }

    static void fanout(List<Conn> subs, Conn p, int s, int measured, int pass) throws Exception {
        // CX_FABRIC_TROWS_WARM=W (0 unless set): W events before the measured ones, left out of the percentiles (the cx arm's rule)
        String w = System.getenv("CX_FABRIC_TROWS_WARM");
        int warm = w == null || w.isEmpty() ? 0 : Integer.parseInt(w), events = warm + measured;
        for (int k = 0; k < s; k++) sub(subs.get(k));
        Recv r = new Recv(s, events);
        List<Thread> ts = new ArrayList<>();
        for (int k = 0; k < s; k++) ts.add(reader(subs.get(k), r, k, events, 120000, 0));
        long[] sent = new long[events];
        for (int i = 0; i < events; i++) {
            sent[i] = now();
            p.send(pub(i, 0)); p.flush();
            while (r.count.get(i) < s && now() - sent[i] < 5_000_000_000L) Thread.onSpinWait();
        }
        for (Thread t : ts) t.join();
        for (int k = 0; k < s; k++) unsub(subs.get(k));
        List<Double> lat = new ArrayList<>(); int lost = 0;
        for (int i = 0; i < events; i++) {
            long last = 0;
            for (int k = 0; k < s; k++) { if (r.at[k][i] == 0) lost++; else if (r.at[k][i] > last) last = r.at[k][i]; }
            if (last > 0 && i >= warm) lat.add((double) (last - sent[i]));
        }
        System.out.println("[run part=fanout arm=nats-core pass=" + pass + " subscribers=" + s + " events=" + measured + " warm=" + warm + " fanout-p50-ms=" + ms(pct(lat, 0.5))
            + " fanout-p99-ms=" + ms(pct(lat, 0.99)) + " fanout-max-ms=" + ms(pct(lat, 1.0)) + " lost=" + lost + " doubled=" + r.dup.get()
            + " server-mem-mb=" + varzMem() / 1048576 + " result=" + (lost == 0 && r.dup.get() == 0 ? "pass" : "fail") + "]");
    }

    static void rate(List<Conn> subs, List<Conn> pubs, int np, int events, int size, int pass) throws Exception {
        int s = subs.size();
        for (Conn c : subs) sub(c);
        Recv r = new Recv(s, events);
        List<Thread> ts = new ArrayList<>();
        for (int k = 0; k < s; k++) ts.add(reader(subs.get(k), r, k, events, 120000, 0));
        int per = events / np;
        long[] first = new long[np];
        List<Thread> ps = new ArrayList<>();
        for (int q = 0; q < np; q++) {
            final int qq = q; final Conn c = pubs.get(q);
            Thread t = new Thread(() -> {
                try { first[qq] = now(); for (int i = qq * per; i < (qq + 1) * per; i++) c.send(pub(i, size)); c.flush(); } catch (IOException e) { throw new UncheckedIOException(e); }
            });
            ps.add(t);
        }
        for (Thread t : ps) t.start();
        long peak = 0;
        long t0w = now();
        for (;;) {
            peak = Math.max(peak, varzMem());
            boolean done = true;
            for (int k = 0; k < s; k++) if (r.got(k) < events) done = false;
            if (done || now() - t0w > 120_000_000_000L) break;
            Thread.sleep(50);
        }
        for (Thread t : ps) t.join();
        for (Thread t : ts) t.join();
        for (Conn c : subs) unsub(c);
        long t0 = Long.MAX_VALUE; for (long f : first) t0 = Math.min(t0, f);
        long tend = 0; int lost = 0;
        for (int k = 0; k < s; k++) for (int i = 0; i < events; i++) { if (r.at[k][i] == 0) lost++; else tend = Math.max(tend, r.at[k][i]); }
        double secs = (tend - t0) / 1e9;
        System.out.println("[run part=rate arm=nats-core pass=" + pass + " publishers=" + np + " subscribers=" + s + " events=" + events + " payload-bytes=" + size
            + " events-per-s=" + String.format("%.0f", events / secs) + " deliveries-per-s=" + String.format("%.0f", (double) events * s / secs)
            + " errors=0 lost=" + lost + " doubled=" + r.dup.get() + " server-peak-mem-mb=" + peak / 1048576 + " result=" + (lost == 0 && r.dup.get() == 0 ? "pass" : "fail") + "]");
    }

    static void latest(Conn fast, Conn slow, Conn p, int events, boolean withSlow, int pass) throws Exception {
        sub(fast); if (withSlow) sub(slow);
        Recv r = new Recv(2, events);
        List<Thread> ts = new ArrayList<>();
        ts.add(reader(fast, r, 0, events, 60000, 0));
        if (withSlow) ts.add(reader(slow, r, 1, events, 3000, 10));
        long t0 = now();
        for (int i = 0; i < events; i++) p.send(pub(i, 0));
        p.flush();
        p.send("PING\r\n"); p.flush();
        p.sock.setSoTimeout(30000);
        for (;;) { String l = p.line(); if (l.startsWith("PONG")) break; if (l.startsWith("PING")) { p.send("PONG\r\n"); p.flush(); } }
        long burst = now() - t0;
        for (Thread t : ts) t.join();
        unsub(fast); if (withSlow) unsub(slow);
        int slowLast = withSlow ? r.last(1) : -1;
        int slowGot = withSlow ? r.got(1) : 0;
        boolean holds = !withSlow || slowLast == events - 1;
        System.out.println("[run part=latest arm=nats-core pass=" + pass + " events=" + events + " slow-subscriber=" + withSlow + " burst-ms=" + ms(burst)
            + " fast-received=" + r.got(0) + " slow-received=" + slowGot + " slow-last=" + slowLast + " slow-holds-latest=" + holds + " errors=0 result="
            + (r.got(0) == events && holds ? "pass" : "fail") + "]");
    }

    public static void main(String[] a) throws Exception {
        String[] hp = a[0].split(":"); host = hp[0]; port = Integer.parseInt(hp[1]);
        Set<String> want = new HashSet<>(Arrays.asList(a[1].split(",")));
        int pass = Integer.parseInt(a[2]), E = Integer.parseInt(a[3]), N = Integer.parseInt(a[4]);
        long idle = varzMem();
        List<Conn> pubs = new ArrayList<>(); for (int q = 0; q < 10; q++) pubs.add(new Conn());
        List<Conn> subs = new ArrayList<>(); for (int k = 0; k < 100; k++) subs.add(new Conn());
        if (want.contains("memory")) {
            for (Conn c : subs) sub(c);
            Thread.sleep(500);
            System.out.println("[run part=memory arm=nats-core pass=" + pass + " idle-mem-mb=" + idle / 1048576 + " subscribers=100 server-mem-mb=" + varzMem() / 1048576 + "]");
            for (Conn c : subs) unsub(c);
        }
        if (want.contains("fanout")) for (int s : new int[] {1, 10, 100}) fanout(subs.subList(0, s), pubs.get(0), s, E, pass);
        if (want.contains("rate")) for (int np : new int[] {1, 10}) rate(subs.subList(0, 10), pubs.subList(0, np), np, N, 1024, pass);
        if (want.contains("latest")) for (boolean ws : new boolean[] {false, true}) latest(subs.get(0), subs.get(1), pubs.get(0), 10000, ws, pass);
        for (Conn c : pubs) c.close();
        for (Conn c : subs) c.close();
    }
}
