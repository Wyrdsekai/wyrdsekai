package org.wyrdsekai.core.agent;

import org.wyrdsekai.core.inference.NowLine;

import java.time.DayOfWeek;
import java.time.Duration;
import java.time.Instant;
import java.time.LocalDate;
import java.time.ZoneId;
import java.time.format.DateTimeFormatter;
import java.time.temporal.ChronoUnit;
import java.time.temporal.TemporalAdjusters;
import java.util.Locale;
import java.util.Optional;
import java.util.regex.Pattern;

/**
 * Formats how long ago a stored memory, fact, or soul fragment happened so
 * companions experience time in context ("yesterday", "3 weeks ago, 24 November",
 * "March 2025") rather than seeing every memory as timeless or stamped with a
 * bare clock time that looks like today.
 *
 * <p>Also resolves relative calendar phrases ("tomorrow", "next weekend",
 * "in 3 days") against the conversation date when structured facts are
 * extracted, and recognizes when a dated plan has passed.</p>
 */
public final class MemoryAge {

    private static final DateTimeFormatter DAY_MONTH =
        DateTimeFormatter.ofPattern("d MMMM", Locale.ENGLISH);
    private static final DateTimeFormatter MONTH_YEAR =
        DateTimeFormatter.ofPattern("MMMM uuuu", Locale.ENGLISH);

    private static final Pattern ISO_DATE =
        Pattern.compile("\\b(\\d{4}-\\d{2}-\\d{2})\\b");
    private static final Pattern IN_DAYS =
        Pattern.compile("(?i)\\bin\\s+(\\d{1,3})\\s+days?\\b");
    private static final Pattern IN_WEEKS =
        Pattern.compile("(?i)\\bin\\s+(\\d{1,2})\\s+weeks?\\b");
    private static final Pattern NEXT_DOW =
        Pattern.compile("(?i)\\b(?:this|next)\\s+(monday|tuesday|wednesday|thursday|friday|saturday|sunday)\\b");

    /**
     * Line-leading echo of one of our parenthesized age tags — stripped from
     * spoken replies if a small model copies it verbatim from a memory bullet.
     * Anchored to line start so natural mid-sentence speech ("I saw you yesterday")
     * is never touched.
     */
    private static final Pattern AGE_TAG_ECHO = Pattern.compile(
        "(?im)^[ \\t]*\\((?:today|earlier today|yesterday|\\d+ days ago"
        + "|\\d+ weeks? ago,\\s+\\d{1,2} [A-Za-z]+"
        + "|\\d{1,2} [A-Za-z]+|[A-Za-z]+ \\d{4})\\)[ \\t]*(?:\\n|$)");

    private MemoryAge() {}

    /** Format an epoch-millisecond timestamp relative to {@code now} in {@code zone}. */
    public static String format(long epochMs, Instant now, ZoneId zone) {
        if (epochMs <= 0L) return "";
        return format(Instant.ofEpochMilli(epochMs), now, zone);
    }

    /**
     * Turn a stored timestamp into a compact parenthesized age/date label,
     * or empty when the timestamp is missing or lies in the future.
     */
    public static String format(Instant when, Instant now, ZoneId zone) {
        if (when == null || !when.isAfter(Instant.EPOCH)) return "";
        var ref = now != null ? now : Instant.now();
        var tz = zone != null ? zone : NowLine.zone();
        var thenDay = when.atZone(tz).toLocalDate();
        var today = ref.atZone(tz).toLocalDate();
        long days = ChronoUnit.DAYS.between(thenDay, today);
        if (days < 0) return "";
        if (days == 0) {
            long mins = Duration.between(when, ref).toMinutes();
            return mins >= 60 ? "(earlier today)" : "(today)";
        }
        if (days == 1) return "(yesterday)";
        if (days < 7) return "(" + days + " days ago)";
        if (days < 28) {
            long weeks = days / 7;
            return "(" + weeks + (weeks == 1 ? " week ago, " : " weeks ago, ")
                + DAY_MONTH.format(thenDay) + ")";
        }
        if (thenDay.getYear() == today.getYear()) {
            return "(" + DAY_MONTH.format(thenDay) + ")";
        }
        return "(" + MONTH_YEAR.format(thenDay) + ")";
    }

    /**
     * Strip a legacy bare {@code "HH:MM "} clock prefix from a stored memory
     * line so a year-old line never appears beside today's now-line as if it
     * happened this afternoon.
     */
    public static String stripClockPrefix(String raw) {
        if (raw == null) return "";
        var s = raw.trim();
        if (s.length() > 6 && s.charAt(2) == ':' && s.charAt(5) == ' '
                && Character.isDigit(s.charAt(0)) && Character.isDigit(s.charAt(1))
                && Character.isDigit(s.charAt(3)) && Character.isDigit(s.charAt(4))) {
            return s.substring(6).stripLeading();
        }
        return s;
    }

    /**
     * Strip an echoed memory-age tag from the start of a line in model output.
     */
    public static String stripAgeEcho(String text) {
        if (text == null || text.indexOf('(') < 0) return text;
        var cleaned = AGE_TAG_ECHO.matcher(text).replaceAll("");
        return cleaned.equals(text) ? text : cleaned.strip();
    }

    /**
     * Resolve common relative calendar phrases against {@code conversationDate},
     * keeping the user's words intact and appending {@code " (YYYY-MM-DD)"}.
     * Leaves values that already carry an ISO date untouched.
     */
    public static String resolveRelativeDate(String value, LocalDate conversationDate) {
        if (value == null || value.isBlank() || conversationDate == null) return value;
        if (ISO_DATE.matcher(value).find()) return value;

        var lower = value.toLowerCase(Locale.ROOT);
        LocalDate resolved = null;
        if (lower.matches(".*\\btomorrow\\b.*")) {
            resolved = conversationDate.plusDays(1);
        } else if (lower.matches(".*\\byesterday\\b.*")) {
            resolved = conversationDate.minusDays(1);
        } else if (lower.matches(".*\\btoday\\b.*") || lower.matches(".*\\btonight\\b.*")) {
            resolved = conversationDate;
        } else if (lower.matches(".*\\bnext\\s+weekend\\b.*")) {
            resolved = conversationDate.with(TemporalAdjusters.next(DayOfWeek.SATURDAY));
        } else if (lower.matches(".*\\bthis\\s+weekend\\b.*")) {
            resolved = conversationDate.with(TemporalAdjusters.nextOrSame(DayOfWeek.SATURDAY));
        } else if (lower.matches(".*\\bnext\\s+week\\b.*")) {
            resolved = conversationDate.plusWeeks(1);
        } else if (lower.matches(".*\\bnext\\s+month\\b.*")) {
            resolved = conversationDate.plusMonths(1);
        } else {
            var mDays = IN_DAYS.matcher(lower);
            var mWeeks = IN_WEEKS.matcher(lower);
            var mDow = NEXT_DOW.matcher(lower);
            if (mDays.find()) {
                resolved = conversationDate.plusDays(Long.parseLong(mDays.group(1)));
            } else if (mWeeks.find()) {
                resolved = conversationDate.plusWeeks(Long.parseLong(mWeeks.group(1)));
            } else if (mDow.find()) {
                var dow = DayOfWeek.valueOf(mDow.group(1).toUpperCase(Locale.ROOT));
                resolved = conversationDate.with(TemporalAdjusters.next(dow));
            }
        }
        return resolved == null ? value : value + " (" + resolved + ")";
    }

    /** Extract the first ISO calendar date ({@code YYYY-MM-DD}) from a fact value, if present. */
    public static Optional<LocalDate> extractIsoDate(String value) {
        if (value == null || value.isBlank()) return Optional.empty();
        var m = ISO_DATE.matcher(value);
        if (!m.find()) return Optional.empty();
        try {
            return Optional.of(LocalDate.parse(m.group(1)));
        } catch (RuntimeException e) {
            return Optional.empty();
        }
    }

    /** Whether {@code value} carries an ISO calendar date strictly before {@code today}. */
    public static boolean isPastDate(String value, LocalDate today) {
        if (today == null) return false;
        return extractIsoDate(value).map(d -> d.isBefore(today)).orElse(false);
    }
}
