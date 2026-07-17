package dev.moony.guard.database;

import com.zaxxer.hikari.HikariConfig;
import com.zaxxer.hikari.HikariDataSource;
import com.zaxxer.hikari.metrics.IMetricsTracker;
import com.zaxxer.hikari.metrics.MetricsTrackerFactory;
import com.zaxxer.hikari.metrics.PoolStats;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/**
 * Production MySQL connection pool, mirroring the settings used in the
 * TypeScript bot's createPool(): fixed pool size, bounded wait time for a
 * connection, idle-connection keepalive, and a log line whenever a new
 * physical connection is opened.
 *
 * Reads the same environment variables as the TS version (DB_HOST,
 * DB_PORT, DB_USER, DB_PASSW, DB_NAME, DB_POOL_SIZE, DB_CONNECT_TIMEOUT)
 * so both services can share one process environment / .env file.
 */
public class DatabasePool {
    private static final Logger logger = LoggerFactory.getLogger(DatabasePool.class);
    private static volatile HikariDataSource pool;

    private DatabasePool() {
    }

    public static synchronized HikariDataSource createPool() {
        if (pool != null) {
            return pool;
        }

        String host = getEnv("DB_HOST", "localhost");
        int port = getEnvInt("DB_PORT", 3306);
        String user = getEnv("DB_USER", "moony");
        String password = getEnv("DB_PASSW", "");
        String database = getEnv("DB_NAME", "guardian");
        int poolSize = getEnvInt("DB_POOL_SIZE", 10);
        int connectTimeoutMs = getEnvInt("DB_CONNECT_TIMEOUT", 10000);

        HikariConfig config = new HikariConfig();

        // jdbc:mysql://host:port/database — serverTimezone=UTC is the JDBC
        // equivalent of the TS pool's timezone: 'Z'.

        config.setJdbcUrl(String.format(
            "jdbc:mysql://%s:%d/%s?serverTimezone=UTC&useSSL=true&allowPublicKeyRetrieval=true",
            host, port, database
        ));

        config.setUsername(user);
        config.setPassword(password);
        config.setDriverClassName("com.mysql.cj.jdbc.Driver");
 
        // connectionLimit equivalent — max simultaneous physical connections.
        config.setMaximumPoolSize(poolSize);
 
        // How long a caller blocks waiting for a free connection before
        // getting a SQLException. mysql2's queueLimit: 0 means "queue
        // forever"; Hikari always enforces *some* ceiling, so this is the
        // closest honest analog rather than a true unlimited queue.
        config.setConnectionTimeout(connectTimeoutMs);
 
        // Actual TCP-level socket connect timeout to the MySQL server —
        // distinct from the pool-wait timeout set above.
        config.addDataSourceProperty("connectTimeout", String.valueOf(connectTimeoutMs));
 
        // Pings idle connections periodically so they don't get silently
        // dropped by a firewall/proxy or MySQL's own wait_timeout. This is
        // the closest Hikari equivalent to enableKeepAlive +
        // keepAliveInitialDelay, though note it's an application-level
        // keepalive query, not a TCP socket keepalive like mysql2's.
        config.setKeepaliveTime(30_000);
 
        config.setPoolName("discord-bot-pool");
        config.setMetricsTrackerFactory(new LoggingMetricsTrackerFactory());

        pool = new HikariDataSource(config);
        logger.info("[Guard::Database] Connection pool created (host={}, db={}, size={})", host, database, poolSize);
 
        return pool;
    }

    public static HikariDataSource getPool() {
        if (pool == null) {
            throw new IllegalStateException("Call DatabasePool.createPool() before getPool().");
        }

        return pool;
    }

    public static synchronized void closePool() {
        if (pool != null) {
            pool.close();
            pool = null;
            logger.info("[Guard::Database] Pool closed");
        }
    }

    private static String getEnv(String key, String fallback) {
        String value = System.getenv(key);
     
        return (value == null || value.isBlank()) ? fallback : value;
    }

    private static int getEnvInt(String key, int fallback) {
        String value = System.getenv(key);
        
        if (value == null || value.isBlank()) {
            return fallback;
        }
        
        try {
            return Integer.parseInt(value);
        } catch (NumberFormatException e) {
            logger.warn("[Guard::Database] Invalid integer for {}: '{}', using default {}", key, value, fallback);
        
            return fallback;
        }
    }

    /**
     * Logs "[Guard::Database] New connection established in pool" for every physical
     * connection HikariCP opens — the equivalent of the TS pool's
     * pool.on('connection', ...) handler.
     */
    private static final class LoggingMetricsTrackerFactory implements MetricsTrackerFactory {
        @Override
        public IMetricsTracker create(String poolName, PoolStats poolStats) {
            return new IMetricsTracker() {
                @Override
                public void recordConnectionCreatedMillis(long connectionCreatedMillis) {
                    logger.debug("[Guard::Database] New connection established in pool ({}ms)", connectionCreatedMillis);
                }
            };
        }
    }
}
