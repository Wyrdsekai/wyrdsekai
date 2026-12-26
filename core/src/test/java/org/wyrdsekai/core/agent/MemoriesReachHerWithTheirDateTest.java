package org.wyrdsekai.core.agent;

import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;
import org.wyrdsekai.core.memory.EntityExtractor;
import org.wyrdsekai.core.memory.MemoryEntityForge;
import org.wyrdsekai.core.memory.MemoryEntityStore;
import org.wyrdsekai.core.memory.MemoryReader;
import org.wyrdsekai.core.persistence.ConversationTurnStore;
import org.wyrdsekai.core.persistence.SchemaInitializer;
import org.wyrdsekai.core.persistence.SqlDialect;
import org.wyrdsekai.core.soul.FragmentKind;
import org.wyrdsekai.core.soul.GenomeProfile;
import org.wyrdsekai.core.soul.SoulFragment;
import org.wyrdsekai.core.soul.SoulFragmentStore;
import org.wyrdsekai.core.soul.SoulManifest;
import org.wyrdsekai.core.soul.SqlSoulStore;

import java.nio.file.Path;
import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import java.time.LocalDate;
import java.time.ZoneOffset;
import java.util.List;

import static org.assertj.core.api.Assertions.assertThat;

/**
 * Pins the felt-time and memory-dating invariants:
 * <ul>
 *   <li>A memory, soul fragment, or formative house fact reaches the prompt with its age/date.</li>
 *   <li>Legacy bare {@code HH:MM } prefixes are stripped on read so old entries never read like today.</li>
 *   <li>After days apart, {@link ConversationTurnStore#lastHeardBefore} supplies the elapsed gap
 *       for {@link TimeContext}, and {@link HouseFacts#setAwokeAt} supplies "Awake for".</li>
 *   <li>A relative plan ("next weekend") resolves to its calendar date against the conversation day
 *       and is marked {@code [past]} by {@link MemoryEntityForge} once that date passes.</li>
 *   <li>A soul fragment replaced twice can still be read in its first form via
 *       {@link SqlSoulStore#loadHistorical} and {@link SoulFragmentStore#fragmentHistory}.</li>
 *   <li>Line-leading echoes of parenthesized age tags are stripped without harming prose.</li>
 * </ul>
 */
@Tag("integration")
class MemoriesReachHerWithTheirDateTest {

    private static final Instant NOW = Instant.parse("2026-12-25T15:00:00Z");

    @Test
    void aMemoryAYearOldReachesThePromptWithItsAge() {
        var yearAgo = Instant.parse("2025-03-14T10:00:00Z");
        var threeWeeksAgo = Instant.parse("2026-11-28T10:00:00Z");
        var yesterday = Instant.parse("2026-12-24T09:00:00Z");

        assertThat(MemoryAge.format(yearAgo, NOW, ZoneOffset.UTC)).isEqualTo("(March 2025)");
        assertThat(MemoryAge.format(threeWeeksAgo, NOW, ZoneOffset.UTC)).isEqualTo("(3 weeks ago, 28 November)");
        assertThat(MemoryAge.format(yesterday, NOW, ZoneOffset.UTC)).isEqualTo("(yesterday)");

        var frag = new SoulFragment(
            "f-old", "memory", "Spring", "Walked through the cedar grove",
            null, null, true, 0.9f, 2, yearAgo, yearAgo, yearAgo, null, null,
            FragmentKind.NARRATIVE, null);
        var rendered = PromptAssembler.buildFragmentContext(null, List.of(frag), NOW, ZoneOffset.UTC);
        assertThat(rendered).contains("[memory, formative] Walked through the cedar grove (March 2025)");

        var house = HouseFacts.buildDated("Mia", List.of(), List.of(), "home-mia",
            List.of(new HouseFacts.Formative("Walked through the cedar grove", yearAgo)),
            ZoneOffset.UTC, NOW);
        assertThat(house).contains("Walked through the cedar grove (March 2025)");
    }

    @Test
    void noMemoryReachesThePromptBeginningWithABareClockTime() {
        assertThat(MemoryAge.stripClockPrefix("14:05 [User fact] Sam likes oolong tea"))
            .isEqualTo("[User fact] Sam likes oolong tea");
        assertThat(MemoryAge.stripClockPrefix("09:30 talked about the tide"))
            .isEqualTo("talked about the tide");
        assertThat(MemoryAge.stripClockPrefix("Not a clock 14:05 in the middle"))
            .isEqualTo("Not a clock 14:05 in the middle");
    }

    @Test
    void afterThreeDaysApartConversationStoreReportsLastHeardAndTimeContextSaysSo(@TempDir Path dir) {
        var jdbc = SchemaInitializer.initialize(dir.resolve("turns.db"));
        var store = new ConversationTurnStore(jdbc);
        var threeDaysAgo = NOW.minus(Duration.ofDays(3));
        store.recordTurn("did:companion:mia", "did:person:sam",
            ConversationTurnStore.ROLE_HEARD, "see you later", threeDaysAgo.toEpochMilli(), "study-sam");
        store.recordTurn("did:companion:mia", "did:person:sam",
            ConversationTurnStore.ROLE_HEARD, "hello again", NOW.toEpochMilli(), "study-sam");

        var prev = store.lastHeardBefore("did:companion:mia", "did:person:sam", NOW.toEpochMilli() - 1000L);
        assertThat(prev).contains(threeDaysAgo);

        // TimeContext uses Instant.now() internally, so test with an instant 3 days before real now
        var realPrev = Instant.now().minus(Duration.ofDays(3));
        var woke = Instant.now().minus(Duration.ofHours(2));
        var line = TimeContext.build(realPrev, woke);
        assertThat(line).contains("Last heard from you: 3 days ago.");
        assertThat(line).contains("Awake for 2 hours.");
    }

    @Test
    void aPlanForNextWeekendResolvesItsDateAndIsMarkedPastTheWeekAfter(@TempDir Path dir) {
        var june10 = LocalDate.of(2026, 6, 10); // Wednesday
        var extracted = EntityExtractor.parse(
            "{\"entities\":[{\"type\":\"plan\",\"role\":\"visit\",\"value\":\"next weekend\"}],\"relations\":[]}");
        var resolved = EntityExtractor.resolveRelativeDates(extracted, june10);
        assertThat(resolved.entities()).hasSize(1);
        var value = resolved.entities().getFirst().value();
        assertThat(value).isEqualTo("next weekend (2026-06-13)");

        var jdbc = SchemaInitializer.initialize(dir.resolve("plans.db"));
        var store = new MemoryEntityStore(jdbc);
        store.insertEntity(new MemoryEntityStore.EntityRow(
            "did:companion:mia", "m-1", "plan", "visit", value,
            Instant.parse("2026-06-10T12:00:00Z").toEpochMilli()));

        var reader = MemoryReader.of("did:person:sam", true);
        // On June 12 (before June 13): still upcoming, NOT marked past.
        MemoryEntityForge.consolidate(jdbc, "did:companion:mia",
            Clock.fixed(Instant.parse("2026-06-12T04:00:00Z"), ZoneOffset.UTC));
        var before = store.findAllForDid("did:companion:mia", 10, reader);
        assertThat(before.getFirst().entityValue()).isEqualTo("next weekend (2026-06-13)");

        // On June 20 (the week after): marked [past], never deleted.
        MemoryEntityForge.consolidate(jdbc, "did:companion:mia",
            Clock.fixed(Instant.parse("2026-06-20T04:00:00Z"), ZoneOffset.UTC));
        var after = store.findAllForDid("did:companion:mia", 10, reader);
        assertThat(after).hasSize(1);
        assertThat(after.getFirst().entityValue()).isEqualTo("next weekend (2026-06-13) [past]");
    }

    @Test
    void aFragmentReplacedTwiceCanStillBeReadInItsFirstForm(@TempDir Path dir) {
        var jdbc = SchemaInitializer.initialize(dir.resolve("history.db"));
        var fragStore = new SoulFragmentStore(jdbc);
        try (var soulStore = new SqlSoulStore(jdbc, SqlDialect.fromJdbcUrl(jdbc),
                fragStore, null, null, null)) {
            var did = "did:key:history-test";
            var profile = new AgentProfile("Mia", "mia", "agent", "companion", "You are Mia.",
                8192, 1024, 0.7, null);
            var v1 = SoulManifest.birth(did, "z6Mk", List.of(), profile, GenomeProfile.defaults())
                .withFragments(List.of(SoulFragment.unembedded("style-core", "style", "Style", "first wording")));
            soulStore.store(v1);

            var v2 = v1.bumpedVersion()
                .withFragments(List.of(SoulFragment.unembedded("style-core", "style", "Style", "second wording")));
            soulStore.store(v2);

            var v3 = v2.bumpedVersion()
                .withFragments(List.of(SoulFragment.unembedded("style-core", "style", "Style", "third wording")));
            soulStore.store(v3);

            // Live latest sees v3
            assertThat(soulStore.latest(did).orElseThrow().soulFragments().getFirst().text())
                .isEqualTo("third wording");
            // Historical v1 still holds its first wording!
            assertThat(soulStore.loadHistorical(did, 1).orElseThrow().soulFragments().getFirst().text())
                .isEqualTo("first wording");
            // Full fragment history preserves all three versions in order.
            assertThat(fragStore.fragmentHistory(did, "style-core"))
                .extracting(SoulFragment::text)
                .containsExactly("first wording", "second wording", "third wording");
        }
    }

    @Test
    void lineLeadingMemoryAgeEchoesAreStrippedWithoutHarmingProse() {
        assertThat(ActionParser.stripSystemPromptFragments("(3 weeks ago, 24 November)\nI remember that book."))
            .isEqualTo("I remember that book.");
        assertThat(ActionParser.stripSystemPromptFragments("(yesterday)\nGood morning."))
            .isEqualTo("Good morning.");
        assertThat(ActionParser.stripSystemPromptFragments("We talked about that yesterday in the Study."))
            .isEqualTo("We talked about that yesterday in the Study.");
    }
}
