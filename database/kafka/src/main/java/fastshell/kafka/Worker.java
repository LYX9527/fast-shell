package fastshell.kafka;

import java.io.OutputStream;
import java.io.PrintStream;
import java.util.Map;
import java.util.concurrent.FutureTask;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;

import fastshell.kafka.Protocol.Reply;
import fastshell.kafka.Protocol.Request;

import static fastshell.kafka.Protocol.error;
import static fastshell.kafka.Protocol.errorCode;
import static fastshell.kafka.Protocol.readRequest;

/** Single-request stdio bridge. Only the installed, pinned Kafka driver knows Kafka types. */
public final class Worker {
    private static final long REQUEST_MILLIS = 18_000;

    private Worker() { }

    public static void main(String[] args) {
        PrintStream protocol = System.out;
        PrintStream silent = new PrintStream(OutputStream.nullOutputStream());
        System.setOut(silent);
        System.setErr(silent);
        // DNS, key providers and third-party JVM shutdown hooks must not hold the worker open.
        Thread.ofPlatform().daemon().start(() -> {
            try {
                Thread.sleep(REQUEST_MILLIS + 2_000);
                Runtime.getRuntime().halt(1);
            } catch (InterruptedException ignored) {
                Thread.currentThread().interrupt();
            }
        });
        AtomicBoolean writeStarted = new AtomicBoolean();
        FutureTask<byte[]> task = new FutureTask<>(() -> {
            try {
                return run(readRequest(System.in), writeStarted);
            } catch (Exception | LinkageError failure) {
                return error(errorCode(failure, writeStarted.get()));
            }
        });
        Thread.ofPlatform().daemon().start(task);
        byte[] result;
        try {
            result = task.get(REQUEST_MILLIS, TimeUnit.MILLISECONDS);
        } catch (Exception failure) {
            result = error(errorCode(failure, writeStarted.get()));
            task.cancel(true);
        }
        protocol.write(result, 0, result.length);
        protocol.flush();
        System.exit(0);
    }

    private static byte[] run(Request request, AtomicBoolean writeStarted) throws Exception {
        Deadline deadline = new Deadline();
        Reply reply = new Reply();
        if (request.operation().equals("schema")) {
            SchemaRegistry.read(request, reply, deadline);
        } else {
            KafkaDriver.verify();
            Map<String, Object> config = Connection.configuration(request);
            switch (request.operation()) {
                case "fetch", "receive" -> new Consumer(deadline, reply).run(request, config);
                case "produce" -> {
                    Admin admin = new Admin(deadline, reply);
                    new Producer(deadline, reply, admin, writeStarted).run(request, config);
                }
                default -> new Admin(deadline, reply).run(request, config, writeStarted);
            }
        }
        return reply.finish();
    }
}
