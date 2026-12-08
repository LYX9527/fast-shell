package fastshell.jdbc;

import java.io.*;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.*;

import static fastshell.jdbc.Protocol.*;

/** Multiplexes a single driver's pipes. Only jobs and lane cleanup threads may call JDBC. */
final class WorkerBroker {
    private static final int LANE_LIMIT = 128, REQUEST_BYTES = 12 * 1024 * 1024;
    private static final long SHUTDOWN_GRACE = TimeUnit.MILLISECONDS.toNanos(1_000);
    private final Engine engine;
    private final DataOutputStream output;
    private final Object state = new Object();
    private final Map<Integer, Lane> lanes = new HashMap<>();
    private final RetainedMemory retained = new RetainedMemory();
    private final Semaphore requestBytes = new Semaphore(REQUEST_BYTES);
    private final BlockingQueue<Reply> replies = new ArrayBlockingQueue<>(LANE_LIMIT + 16);
    private final ThreadPoolExecutor connections = pool("jdbc-connect-", 4);
    private final ThreadPoolExecutor bulk = pool("jdbc-bulk-", 3);
    private final ThreadPoolExecutor small = pool("jdbc-small-", 6);
    private volatile boolean stopping;
    private long shutdownDeadline;

    WorkerBroker(Engine engine, DataOutputStream output) {
        this.engine = engine;
        this.output = output;
    }

    private static ThreadPoolExecutor pool(String name, int size) {
        // Use small, separate platform pools: several Java 21 drivers block while holding monitors.
        // Pinning virtual-thread carriers there could delay unrelated operations or their cancellation.
        var pool = new ThreadPoolExecutor(size, size, 5, TimeUnit.SECONDS,
                new ArrayBlockingQueue<>(LANE_LIMIT), Thread.ofPlatform().daemon().name(name, 1).factory());
        pool.allowCoreThreadTimeOut(true);
        return pool;
    }

    private ThreadPoolExecutor executor(int op) {
        if (op == CONNECT) return connections;
        if (isGridReply(op) || op == OBJECTS || op == OBJECT_PAGE || op == DATABASES || op == DATABASE_PAGE
                || op == PLAN_EDIT || op == APPLY_EDIT) return bulk;
        return small;
    }

    private static final class Lane {
        final int id;
        final Worker worker;
        Job active;
        volatile boolean closing;
        boolean cleaning;

        Lane(int id, Worker worker) { this.id = id; this.worker = worker; }
    }

    private record Reply(Lane lane, ByteArrayOutputStream bytes, CountDownLatch written) {
        void done() { if (written != null) written.countDown(); }
    }

    void run(DataInputStream input) {
        Thread.ofPlatform().daemon().name("jdbc-replies").start(this::writeReplies);
        ProcessHandle.current().parent().ifPresent(parent -> Thread.ofPlatform().daemon().name("jdbc-parent").start(() -> {
            try {
                while (parent.isAlive()) Thread.sleep(250);
                shutdown();
            } catch (InterruptedException ignored) { Thread.currentThread().interrupt(); }
        }));
        try { readRequests(input); }
        catch (IOException ignored) { /* EOF or broken host pipe. */ }
        finally { shutdown(); }
    }

    private void readRequests(DataInputStream input) throws IOException {
        while (!stopping) {
            int size = input.readInt();
            if (size < HEADER_SIZE || size > EDIT_REQUEST_MAX || input.readUnsignedByte() != VERSION) return;
            int id = input.readInt(), laneID = input.readInt(), op = input.readUnsignedByte();
            int length = size - HEADER_SIZE;
            if (op == CLOSE || id == 0 || laneID == 0) {
                input.skipNBytes(length);
                if (op == CLOSE && id == 0 && laneID != 0 && length == 0) {
                    synchronized (state) {
                        var lane = lanes.get(laneID);
                        if (lane != null) closeLane(lane);
                    }
                } else if (id != 0 && laneID != 0) {
                    enqueueError(id, laneID, ERROR_INVALID);
                }
                continue;
            }
            if (op != PLAN_EDIT && op != APPLY_EDIT && size > REQUEST_MAX) {
                input.skipNBytes(length);
                enqueueError(id, laneID, ERROR_INVALID);
                continue;
            }
            if (!requestBytes.tryAcquire(length)) {
                input.skipNBytes(length);
                enqueueError(id, laneID, ERROR_BUSY);
                continue;
            }
            boolean accepted = false;
            try {
                byte[] payload = new byte[length];
                input.readFully(payload);
                int error = dispatch(id, laneID, op, payload);
                accepted = error == 0;
                if (!accepted) enqueueError(id, laneID, error);
            } finally {
                if (!accepted) requestBytes.release(length);
            }
        }
    }

    private int dispatch(int id, int laneID, int op, byte[] payload) {
        synchronized (state) {
            if (stopping) return ERROR_BUSY;
            var lane = lanes.get(laneID);
            if (op == CONNECT) {
                if (lane != null) return ERROR_INVALID;
                if (lanes.size() == LANE_LIMIT) return ERROR_BUSY;
                lane = new Lane(laneID, new Worker(engine, retained));
                // Register before scheduling; other lanes' CONNECT ids may arrive in any order.
                lanes.put(laneID, lane);
            } else if (lane == null || lane.closing) {
                return ERROR_LANE_CLOSED;
            } else if (lane.active != null) {
                return ERROR_INVALID;
            }
            var job = new Job(lane, id, op, payload);
            lane.active = job;
            executor(op).execute(job); // At most one queued job per lane; the queue fits every lane.
            return 0;
        }
    }

    private void enqueueError(int id, int laneID, int status) throws IOException {
        synchronized (state) {
            if (!stopping && !replies.offer(new Reply(null, reply(id, laneID, status), null))) {
                // Do not let a host that floods rejected commands grow an unbounded error queue.
                throw new IOException("Reply queue full");
            }
        }
    }

    private void writeReplies() {
        try {
            while (!stopping) {
                var reply = replies.take();
                try {
                    if (stopping || (reply.lane != null && reply.lane.closing)) continue;
                    output.writeInt(reply.bytes.size());
                    reply.bytes.writeTo(output);
                    output.flush();
                } finally { reply.done(); }
            }
        } catch (IOException | InterruptedException ignored) { shutdown(); }
    }

    private final class Job implements Runnable {
        private final Lane lane;
        private final int id, op;
        private byte[] payload;
        private Thread runner;

        Job(Lane lane, int id, int op, byte[] payload) {
            this.lane = lane; this.id = id; this.op = op; this.payload = payload;
        }

        synchronized void interrupt() { if (runner != null) runner.interrupt(); }

        void releasePayload() {
            int length = payload.length;
            payload = null;
            requestBytes.release(length);
        }

        @Override public void run() {
            synchronized (this) { runner = Thread.currentThread(); }
            ByteArrayOutputStream result = null;
            boolean retire = false;
            try {
                if (!lane.closing) result = lane.worker.handle(id, lane.id, op, payload);
                retire = !lane.worker.session.connected();
                if (retire && op != CONNECT) result = reply(id, lane.id, ERROR_LANE_CLOSED);
            } catch (IOException | RuntimeException | AssertionError ex) {
                // Unexpected failures may leave driver/session state indeterminate. Retire only this lane.
                result = reply(id, lane.id, op == CONNECT ? ERROR_CONNECT : ERROR_LANE_CLOSED);
                retire = true;
            } finally {
                synchronized (this) { runner = null; }
                releasePayload();
                // It is safe to reuse this thread; never inherit a prior lane's interrupted status.
                Thread.interrupted();
            }
            var written = new CountDownLatch(1);
            boolean queued = false, overflow = false;
            synchronized (state) {
                // Clear in-flight before the writer can expose the reply. Enqueue under the same lock
                // used by dispatch so any next request's reply cannot overtake this one.
                lane.active = null;
                if (!stopping && !lane.closing && result != null) {
                    queued = replies.offer(new Reply(retire ? null : lane, result, written));
                    overflow = !queued;
                }
                if (retire && !lane.closing) closeLane(lane);
                else finishClosing(lane);
            }
            if (overflow) shutdown();
            // Keep this executor slot charged until stdout drains the frame. A slow reader therefore
            // cannot accumulate a large result per lane, even if queries complete much faster than I/O.
            if (queued) try { written.await(); }
            catch (InterruptedException ignored) { Thread.currentThread().interrupt(); }
        }
    }

    // Caller must hold state. Logical cancellation and detaching ownership are non-blocking.
    private void closeLane(Lane lane) {
        if (lane.closing) return;
        lane.closing = true;
        var cancellation = lane.worker.session.cancel();
        var active = lane.active;
        if (active != null && executor(active.op).remove(active)) {
            active.releasePayload();
            lane.active = null;
        }
        lane.cleaning = cancellation.connection() != null || lane.active != null;
        if (lane.cleaning) Thread.ofVirtual().name("jdbc-cancel").start(() -> {
            try {
                Thread cancel = null;
                if (cancellation.statement() != null) {
                    // Give the driver a chance to cancel on the server before closing its socket.
                    // A driver may block in cancel, so don't make the lane's abort depend on it.
                    cancel = Thread.ofVirtual().start(() -> Session.cancelStatement(cancellation.statement()));
                    cancel.join(350);
                }
                if (active != null) active.interrupt();
                if (cancellation.connection() != null) Session.abort(cancellation.connection());
                // Keep a lane slot until its cancellation has actually finished.
                if (cancel != null) cancel.join();
            } catch (InterruptedException ignored) {
                Thread.currentThread().interrupt();
            } finally {
                synchronized (state) {
                    lane.cleaning = false;
                    finishClosing(lane);
                }
            }
        });
        finishClosing(lane);
    }

    private void finishClosing(Lane lane) {
        if (lane.closing && !lane.cleaning && lane.active == null && lanes.remove(lane.id, lane)) {
            lane.worker.clearRetainedState();
            state.notifyAll();
        }
    }

    private void shutdown() {
        synchronized (state) {
            if (!stopping) {
                stopping = true;
                shutdownDeadline = System.nanoTime() + SHUTDOWN_GRACE;
                for (var lane : List.copyOf(lanes.values())) closeLane(lane);
                for (Reply reply; (reply = replies.poll()) != null; ) reply.done();
            }
            while (!lanes.isEmpty()) {
                long remaining = shutdownDeadline - System.nanoTime();
                if (remaining <= 0) break;
                try { TimeUnit.NANOSECONDS.timedWait(state, remaining); }
                catch (InterruptedException ignored) { break; }
            }
        }
        // A third-party driver can keep non-daemon threads or ignore cleanup. Do not orphan the worker.
        Runtime.getRuntime().halt(0);
    }
}
