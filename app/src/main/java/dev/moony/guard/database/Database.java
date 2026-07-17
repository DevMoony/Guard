package dev.moony.guard.database;

import com.zaxxer.hikari.HikariDataSource;

import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.ResultSetMetaData;
import java.sql.SQLException;
import java.sql.Statement;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Optional;

/**
 * Query helpers mirroring the TS module's query(), queryOne(), execute(),
 * and transaction() functions. Every method acquires a connection from
 * DatabasePool and releases it via try-with-resources — the equivalent of
 * the TS version's conn.release() in a finally block.
 *
 * JDBC doesn't hand back generic "row objects" the way mysql2 does, so
 * there are two flavors of read here: a typed one where you supply a
 * RowMapper<T> (like Spring's JdbcTemplate), and an untyped one that
 * returns List<Map<String, Object>> — closer to what RowDataPacket[]
 * feels like from JS if you don't want to define a mapper for a one-off
 * query.
 */
public final class Database {
    private Database() {
    }

    @FunctionalInterface
    public interface RowMapper<T> {
        T map(ResultSet rs) throws SQLException;
    }

    /**
     * Same shape as running fn against a transactional Connection in the
     * TS version. Declared to throw SQLException (checked) so callers
     * can't silently ignore a failed transaction.
     */
    @FunctionalInterface
    public interface TransactionBody<T> {
        T run(Connection conn) throws SQLException;
    }

    /**
     * Java has no built-in ResultSetHeader; this is the affectedRows/insertId pair.
     */
    public record UpdateResult(long affectedRows, long insertId) {
    }

    // --- Typed query: caller supplies a RowMapper<T> -----------------------

    public static <T> List<T> query(String sql, RowMapper<T> mapper, Object... params) throws SQLException {
        try (Connection conn = getPool().getConnection();
                PreparedStatement ps = conn.prepareStatement(sql)) {

            bindParams(ps, params);

            try (ResultSet rs = ps.executeQuery()) {
                List<T> results = new ArrayList<>();

                while (rs.next()) {
                    results.add(mapper.map(rs));
                }

                return results;
            }
        }
    }

    public static <T> Optional<T> queryOne(String sql, RowMapper<T> mapper, Object... params) throws SQLException {
        List<T> rows = query(sql, mapper, params);

        return rows.isEmpty() ? Optional.empty() : Optional.of(rows.get(0));
    }

    // --- Untyped query: rows come back as column-name -> value maps --------

    public static List<Map<String, Object>> query(String sql, Object... params) throws SQLException {
        return query(sql, Database::rowToMap, params);
    }

    public static Optional<Map<String, Object>> queryOne(String sql, Object... params) throws SQLException {
        List<Map<String, Object>> rows = query(sql, params);

        return rows.isEmpty() ? Optional.empty() : Optional.of(rows.get(0));
    }

    // --- Mutations -----------------------------------------------------

    /**
     * Runs an INSERT/UPDATE/DELETE. Returns affected row count plus the
     * generated key if the table has an auto-increment column — the
     * equivalent of the TS version's ResultSetHeader.
     */
    public static UpdateResult execute(String sql, Object... params) throws SQLException {
        try (Connection conn = getPool().getConnection();
                PreparedStatement ps = conn.prepareStatement(sql, Statement.RETURN_GENERATED_KEYS)) {
            bindParams(ps, params);
            int affectedRows = ps.executeUpdate();

            long insertId = 0;
            try (ResultSet keys = ps.getGeneratedKeys()) {
                if (keys.next()) {
                    insertId = keys.getLong(1);
                }
            }

            return new UpdateResult(affectedRows, insertId);
        }
    }

    // --- Transactions ----------------------------------------------------

    /**
     * Runs `body` inside a transaction on a single Connection, committing
     * on success and rolling back on any exception — same contract as the
     * TS transaction() helper. The connection's original autoCommit state
     * is restored before it's returned to the pool.
     */
    public static <T> T transaction(TransactionBody<T> body) throws SQLException {
        try (Connection conn = getPool().getConnection()) {
            boolean originalAutoCommit = conn.getAutoCommit();

            conn.setAutoCommit(false);
            try {
                T result = body.run(conn);
                conn.commit();

                return result;
            } catch (Exception e) {
                conn.rollback();
                if (e instanceof SQLException sqlException) {
                    throw sqlException;
                }

                throw new SQLException("Transaction failed", e);
            } finally {
                conn.setAutoCommit(originalAutoCommit);
            }
        }
    }

    // --- Internals -----------------------------------------------------
 
    private static HikariDataSource getPool() {
        return DatabasePool.getPool();
    }
 
    private static void bindParams(PreparedStatement ps, Object... params) throws SQLException {
        if (params == null) {
            return;
        }
        
        for (int i = 0; i < params.length; i++) {
            ps.setObject(i + 1, params[i]);
        }
    }
 
    private static Map<String, Object> rowToMap(ResultSet rs) throws SQLException {
        ResultSetMetaData meta = rs.getMetaData();
        Map<String, Object> row = new LinkedHashMap<>();
        
        for (int i = 1; i <= meta.getColumnCount(); i++) {
            row.put(meta.getColumnLabel(i), rs.getObject(i));
        }

        return row;
    }
}
