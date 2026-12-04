package fastshell.kafka;

import java.time.Duration;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;

/** A common request budget shared by all stages, including a producer's metadata preflight. */
final class Deadline {
    private final long deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(16);
    static final long API_MILLIS = 5_000;

    long cutoffAfterSeconds(int seconds) {
        return Math.min(deadline, System.nanoTime() + TimeUnit.SECONDS.toNanos(seconds));
    }

    long remaining(long maxMillis) throws TimeoutException {
        long millis = TimeUnit.NANOSECONDS.toMillis(deadline - System.nanoTime());
        if (millis <= 0) throw new TimeoutException();
        return Math.min(maxMillis, millis);
    }

    Duration duration(long maxMillis) throws TimeoutException {
        return Duration.ofMillis(remaining(maxMillis));
    }
}
