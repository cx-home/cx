// fabric.md §10.1 Rows (cx-platform-fabric#5), the Kafka arm (decision 65 (a): Kafka is the reference): the
// clients of the same workload as fabric_rows_test.v, over Kafka's own client library, run inside the broker
// image on the brokers' network. Every line is the cx harness's format, so fabric_rows_test.v reads both arms
// with one parser: "PUB <tag> <seq> <t0-ns> <t1-ns>", "ERR <tag> <why> <t0-ns> <t1-ns>", "GOT <seq> <tag> <t-ns>",
// times on the epoch clock. A stream is a record key on its own partition (one partition per group).
//
//   load <bootstrap> <topic> <dir> <k> <mark-at> <stream>:<partition> ...
//        one observer per stream (assigned to the stream's partition from its first offset, attached before any
//        publish, ending at k events or 60 s without one; obs<i>.log, obs<i>.started), then one publishing client per stream, each publishing k events one
//        after another, each acknowledged by every in-sync copy (acks=all) before the next (pub<i>.log); after the
//        mark-at-th answer of client 0 "1" goes to pub.mark (0: never)
//   sub  <bootstrap> <topic> <stream> <n> <deadline-ms> <dir> <name>
//        a consumer of group "g", committing every delivery before the next (<name>.log, <name>.started once a
//        partition is assigned)
import java.nio.file.*;
import java.time.Instant;
import java.util.*;
import java.util.concurrent.*;
import org.apache.kafka.clients.consumer.*;
import org.apache.kafka.clients.producer.*;
import org.apache.kafka.common.TopicPartition;
import org.apache.kafka.common.serialization.*;

public class FabricRowsKafka {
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

    static Properties consumerProps(String bootstrap, String group) {
        Properties p = new Properties();
        p.put("bootstrap.servers", bootstrap);
        p.put("key.deserializer", StringDeserializer.class.getName());
        p.put("value.deserializer", StringDeserializer.class.getName());
        p.put("enable.auto.commit", "false");
        p.put("auto.offset.reset", "earliest");
        p.put("fetch.max.wait.ms", "1");
        if (group != null) p.put("group.id", group);
        return p;
    }

    public static void main(String[] a) throws Exception {
        if (a[0].equals("load")) load(a);
        else if (a[0].equals("sub")) sub(a);
        else throw new IllegalArgumentException(a[0]);
    }

    static void load(String[] a) throws Exception {
        String bootstrap = a[1], topic = a[2];
        Path dir = Path.of(a[3]);
        int k = Integer.parseInt(a[4]), markAt = Integer.parseInt(a[5]);
        int n = a.length - 6;
        String[] streams = new String[n];
        int[] parts = new int[n];
        for (int i = 0; i < n; i++) {
            String[] sp = a[6 + i].split(":");
            streams[i] = sp[0];
            parts[i] = Integer.parseInt(sp[1]);
        }
        ExecutorService ex = Executors.newCachedThreadPool();
        CountDownLatch attached = new CountDownLatch(n);
        List<Future<?>> obs = new ArrayList<>();
        for (int i = 0; i < n; i++) {
            final int c = i;
            obs.add(ex.submit(() -> {
                StringBuilder out = new StringBuilder();
                try (KafkaConsumer<String, String> co = new KafkaConsumer<>(consumerProps(bootstrap, null))) {
                    TopicPartition tp = new TopicPartition(topic, parts[c]);
                    co.assign(List.of(tp));
                    co.seekToBeginning(List.of(tp));
                    co.position(tp);
                    put(dir.resolve("obs" + c + ".started"), "1");
                    attached.countDown();
                    int got = 0;
                    long last = System.nanoTime();
                    while (got < k && System.nanoTime() - last < 60_000_000_000L) {
                        for (ConsumerRecord<String, String> r : co.poll(java.time.Duration.ofMillis(100))) {
                            long t = now();
                            if (!streams[c].equals(r.key())) continue;
                            got++;
                            last = System.nanoTime();
                            out.append("GOT ").append(r.offset() + 1).append(' ').append(r.value()).append(' ').append(t).append('\n');
                        }
                    }
                }
                put(dir.resolve("obs" + c + ".log"), out.toString());
                return null;
            }));
        }
        attached.await();
        List<Future<?>> pubs = new ArrayList<>();
        for (int i = 0; i < n; i++) {
            final int c = i;
            pubs.add(ex.submit(() -> {
                Properties p = new Properties();
                p.put("bootstrap.servers", bootstrap);
                p.put("key.serializer", StringSerializer.class.getName());
                p.put("value.serializer", StringSerializer.class.getName());
                p.put("acks", "all");
                p.put("enable.idempotence", "true");
                p.put("linger.ms", "0");
                StringBuilder out = new StringBuilder();
                try (KafkaProducer<String, String> pr = new KafkaProducer<>(p)) {
                    pr.partitionsFor(topic);
                    for (int e = 1; e <= k; e++) {
                        String tag = "c" + c + "e" + e;
                        long t0 = now();
                        try {
                            RecordMetadata m = pr.send(new ProducerRecord<>(topic, parts[c], streams[c], tag)).get();
                            long t1 = now();
                            out.append("PUB ").append(tag).append(' ').append(m.offset() + 1).append(' ').append(t0).append(' ').append(t1).append('\n');
                        } catch (ExecutionException x) {
                            long t1 = now();
                            out.append("ERR ").append(tag).append(' ').append(x.getCause().getClass().getSimpleName()).append(' ').append(t0).append(' ').append(t1).append('\n');
                        }
                        if (c == 0 && e == markAt) put(dir.resolve("pub.mark"), "1");
                    }
                }
                put(dir.resolve("pub" + c + ".log"), out.toString());
                return null;
            }));
        }
        for (Future<?> f : pubs) f.get();
        for (Future<?> f : obs) f.get();
        ex.shutdown();
    }

    static void sub(String[] a) throws Exception {
        String bootstrap = a[1], topic = a[2], stream = a[3];
        int n = Integer.parseInt(a[4]);
        long deadline = Long.parseLong(a[5]) * 1_000_000L;
        Path dir = Path.of(a[6]);
        String name = a[7];
        Path log = dir.resolve(name + ".log");
        try (KafkaConsumer<String, String> co = new KafkaConsumer<>(consumerProps(bootstrap, "g"))) {
            co.subscribe(List.of(topic), new ConsumerRebalanceListener() {
                public void onPartitionsRevoked(Collection<TopicPartition> ps) {}
                public void onPartitionsAssigned(Collection<TopicPartition> ps) {
                    put(dir.resolve(name + ".started"), "1");
                }
            });
            int got = 0;
            long last = System.nanoTime();
            boolean began = false;
            while (got < n && (!began || System.nanoTime() - last < deadline)) {
                for (ConsumerRecord<String, String> r : co.poll(java.time.Duration.ofMillis(100))) {
                    long t = now();
                    if (!stream.equals(r.key())) continue;
                    put(log, "GOT " + (r.offset() + 1) + " " + r.value() + " " + t + "\n");
                    co.commitSync(Map.of(new TopicPartition(r.topic(), r.partition()), new OffsetAndMetadata(r.offset() + 1)));
                    got++;
                    began = true;
                    last = System.nanoTime();
                }
                if (!began && System.nanoTime() - last > 120_000_000_000L) break;
            }
        }
    }
}
