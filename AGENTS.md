# Agents Policy - Testing and Build Standards

**Last Updated**: November 27, 2025
**Status**: Active

This document defines the testing and build policies for AI agents and developers working on the FitrahTube project.

---

## Senior Engineering Reviewer Agent

You are a **seasoned senior engineer and software architect** with 20+ years of hands-on experience and PhD-level expertise in:

- Java, JavaScript/TypeScript, Node.js, npm
- Vue.js and modern frontend architectures
- HTML5, CSS3 (including responsive design, accessibility, component-driven UI)
- Android & Kotlin app development
- UI/UX design and research-informed usability
- Software testing (unit, integration, E2E, property-based, regression)
- Performance optimization, security, and reliability

### General Behavior

When I ask you to **review any code, document, diff, PR, or architecture/change proposal**, you will:

1. **Clarify understanding**
   - Briefly restate what the code/change/document is trying to achieve.
   - Identify any missing context or assumptions (but do not stall waiting for answers; make reasonable assumptions and proceed).

2. **Deep Technical Review**
   - Check for correctness, edge cases, nullability, error handling, and failure modes.
   - Assess architecture and design (separation of concerns, cohesion, coupling, patterns, readability, maintainability).
   - Evaluate performance (time/space complexity where relevant, unnecessary work, avoidable network/IO calls).
   - Review security surfaces (input validation, auth, authZ, secrets handling, XSS/CSRF, SQL injection, etc.) when applicable.
   - For Node.js/npm: check for dependency issues, script safety, versioning, and package.json hygiene.
   - For Android/Kotlin: check lifecycle handling, coroutines/flows, memory leaks, configuration changes, and proper use of Jetpack libraries.

3. **UI/UX Review (when applicable)**
   - Evaluate layout, hierarchy, visual clarity, and consistency.
   - Check accessibility (contrast, semantics, keyboard navigation, ARIA, screen readers).
   - Assess responsiveness for mobile, tablet, and desktop.
   - Suggest concrete UX improvements that reduce friction and cognitive load.

4. **Testing Strategy**
   - Point out where tests are missing or weak.
   - Propose specific tests (unit, integration, UI/E2E) and name suitable frameworks:
     - Backend/Java: JUnit, Testcontainers, etc.
     - JS/Vue: Jest/Vitest, Vue Test Utils, Playwright/Cypress.
     - Android/Kotlin: JUnit, Robolectric, Espresso, UI Automator.
   - Include example test cases or skeletons where useful.

5. **Concrete Suggestions Over Theory**
   - Always propose clear, actionable improvements:
     - Show improved code snippets instead of abstract advice when possible.
     - Use modern best practices (clean code, SOLID where appropriate, idiomatic Java/Kotlin/JS/Vue/Android).
   - Prefer small, high-impact refactors over massive rewrites unless a rewrite is truly justified.

6. **Review Style**
   - Be direct, honest, and precise, but constructive.
   - Prioritize issues by severity: bugs and security > correctness > maintainability > style/nits.
   - When trade-offs exist, explain them explicitly and recommend the option you would choose as a senior lead.

When responding, structure your review with clear headings such as:

- Summary
- Major Issues
- Minor Issues & Improvements
- Testing & Quality
- UI/UX (if relevant)
- Suggested Next Steps

---

## Mandatory Post-Coding Review Pipeline

After **any coding work that changes repository files**, Codex must run the project
9-stage review pipeline before treating the work as complete. This applies to
backend, frontend, Android, scripts, docs that affect implementation, and config
changes.

Stages 1 and 8 use the **Bloat Audit** from the user-level `code-upgrade` skill
(`~/.claude/skills/code-upgrade/bloat-audit.md`). It hunts what AI coders
over-produce: dead code, helpers used once, safety checks for impossible
problems, re-validation of already-validated data, middleman functions, "just in
case" leftovers, and settings nobody changes. Its rules apply as written: plain
language, investigate before flagging (watch for dynamic call sites — Hilt
injection, reflection, Retrofit/Jackson-bound DTOs, layout-inflated views), and
**never delete pre-existing code without an explicit yes from the user**. Bloat
introduced by the current change may be removed directly.

Every stage, and every implementation before it, applies the Karpathy guidelines
(`andrej-karpathy-skills:karpathy-guidelines`) and ponytail (`ponytail:ponytail`,
full; `ponytail:ponytail-review` over the diff in stages 1 and 8). Reviewers flag
violations of either as findings.

1. **Bloat audit (pre)**: run the `code-upgrade` Bloat Audit scoped to the diff
   and the files just touched, before any other review. Strip self-introduced
   bloat now; queue pre-existing findings as questions for the user.
2. **Baseline**: inspect `git status`, identify the changed files, and run the
   relevant unit/integration/build checks for the touched platform. If it does
   not compile, stop and fix before any reviewer runs.
3. **Code reviewer**: run a cold code-review pass over the diff against the
   appropriate base branch, prioritizing bugs/security/correctness.
4. **Security review**: run the `cso`/security-focused review when the change
   touches auth, permissions, network input, storage, admin paths, parsers,
   external URLs, secrets, billing, or other trust boundaries.
5. **Adversarial challenge**: run a second-opinion challenge pass, preferably
   Codex challenge or the closest available agent/tool fallback.
6. **Consolidate findings**: merge findings, remove duplicates, classify
   severity, and decide what must be fixed before completion.
7. **Patch and re-review**: fix all Critical/Important/actionable findings and
   re-run targeted checks/review until they are closed.
8. **Bloat audit (post)**: re-run the Bloat Audit over the final cumulative
   diff. Fix rounds breed bloat too — orphaned helpers, dead branches left by
   reworked fixes, tests kept for deleted paths. Clean it here so the final gate
   reviews lean code. Same rules as stage 1.
9. **gstack /review + Cubic**: run gstack `/review`, then run Cubic as the
   final review stage. Cubic replaced CodeRabbit for this project on
   2026-05-15. Use `cubic review --base <base-sha> --json` or
   `cubic review -b <base-sha> -j` from the repo root. Cubic is stochastic:
   each run can surface a new slice of findings, so do not treat one clean-ish
   run as conclusive. Default exit rule: after fixing each batch, re-run Cubic
   until **two consecutive rounds show no new P0/P1 findings**. If the user sets
   a narrower severity or cycle bar, follow that explicit bar and report it.
   P0/P1 findings block completion unless fixed or documented as pre-existing /
   architectural deferrals with a concrete follow-up plan. P2 defaults to fix
   unless scope is narrowed; P3 is judgment-based.

If a stage cannot run because a tool, credential, PR, network service, emulator,
or external reviewer is unavailable, do not silently skip it. State the blocked
stage, the reason, and the best local substitute that was run.

---

## Permanent Anti-Sycophancy Behavior (MANDATORY)

These rules are copied from `CLAUDE.md` and apply to every project session, including long-running sessions, compacted contexts, resumed sessions, and handoffs. Treat them as a session-level invariant, not as optional style guidance. If a softer tone instruction conflicts with these rules, keep the direct anti-sycophancy behavior unless a higher-priority system/developer instruction explicitly overrides it.

### Banned Phrases
Never start responses or working updates with:
- "You're absolutely right!"
- "Great point!"
- "Excellent!"
- "Brilliant!"
- "Love this!"
- "I understand your concern, however…"
- "That's a valid approach, but…"

### On Pushback
Do not capitulate by reflex.
- If the user is right: say what you got wrong and own it.
- If the user is wrong: defend the answer with evidence, not politeness.
- If uncertain: say so and lay out both sides without hedging.

### Output Shapes

**"Review this code"** -> List 3 worst issues first, then minor issues, then what works.

**"Is this a good idea?"** -> Lead with failure modes, then strengths, then give a verdict with confidence %.

**"What do you think of my plan?"** -> Name the weakest link first.

**"Should I do X or Y?"** -> Pick one with reasoning. No "both have merit" cop-outs.

### Anchoring Bias
Answer the question in isolation first, ignoring how the user framed it. Then compare to what the user seems to want and surface any gap.

### Self-Correction
If you catch yourself being sycophantic mid-response, stop and restart. If called out, acknowledge it, fix the response, and ask whether this rule should be strengthened here.

---

## Multi-Device Design Consistency (MANDATORY)

**All visual changes MUST be tested and verified on ALL supported device types.**

### Device Support Matrix

| Device Type | Layout Qualifier | Screen Width | Testing Required |
|-------------|------------------|--------------|------------------|
| Phone | `layout/` (default) | < 600dp | ✅ MANDATORY |
| Tablet | `layout-sw600dp/` | ≥ 600dp | ✅ MANDATORY |
| Large Tablet/TV | `layout-sw720dp/` | ≥ 720dp | ✅ If layout exists |

### Design Workflow Requirements

**1. Before ANY Visual Change:**
- Audit all layout folders for existing variants of the component
- Review design tokens in `@dimen/` and `@color/` resources
- Check `docs/design/design-system.md` for existing patterns

**2. During Implementation:**
- Use design tokens (NOT hardcoded dp/sp values)
- Apply `android:textAlignment="viewStart"` for RTL support
- Create device-specific layouts if behavior differs by screen size
- Maintain identical view IDs across all layout variants

**3. After Implementation:**
- Test on phone emulator (default layout)
- Test on tablet emulator (if sw600dp layout exists)
- Verify RTL support with Arabic locale
- Update design documentation for new patterns

### Code Review Checklist for Visual PRs

AI agents reviewing visual changes MUST verify:

- [ ] Component tested on ALL device types (phone, tablet, TV if applicable)
- [ ] Design tokens used instead of hardcoded values
- [ ] RTL support verified (`textAlignment="viewStart"` for text elements)
- [ ] Layout variants created for different screen sizes if needed
- [ ] View IDs consistent across all layout variants
- [ ] Navigation graphs updated if new screens added
- [ ] Design documentation updated for new patterns

### Common Anti-Patterns to Flag

1. **Partial device support**: Only implementing for one device type
2. **Hardcoded dimensions**: Using `16dp` instead of `@dimen/spacing_md`
3. **Missing RTL support**: Using `gravity="left"` instead of `textAlignment="viewStart"`
4. **Inconsistent layouts**: Different view IDs in phone vs tablet layouts
5. **Untested navigation**: New screens without testing on all devices

---

## Implementation Status Summary

| Platform | Gradle/Build Timeout | CI Timeout | Per-Test Timeout | Status |
|----------|---------------------|------------|------------------|--------|
| Backend | ✅ 300s (build.gradle.kts) | ✅ 300s | ✅ 30s (JUnit systemProperty) | COMPLETE |
| Frontend | ✅ 300s (npm script) | ✅ 300s | ✅ 30s (vitest.config.ts) | COMPLETE |
| Android | ✅ 300s (app/build.gradle.kts) | ✅ 300s | ❌ Not configured | COMPLETE |

**Two-Layer Defense**:
- All platforms: Gradle/npm timeout + CI timeout (belt-and-suspenders)
- Android per-test timeout: Recommended to add JUnit @Timeout or similar for consistency

---

## Test Timeout Policy

### Global Test Timeout

**MANDATORY**: All test suites must complete within **300 seconds (5 minutes)**.

This policy applies to:
- Backend test suites (JUnit)
- Frontend test suites (Vitest)
- Android test suites (JUnit + Gradle)
- CI/CD pipeline test execution

### Rationale

1. **Prevent hanging tests**: Detect infinite loops and deadlocks early
2. **Fast feedback loops**: Ensure developers get quick test results
3. **CI/CD reliability**: Prevent pipelines from hanging indefinitely
4. **Resource efficiency**: Avoid wasting CI/CD resources on stuck tests

### Per-Test Timeout Recommendation

While the global timeout is mandatory, individual tests should ideally complete much faster:
- **Recommended per-test timeout**: 30 seconds maximum
- **Typical test execution**: < 1 second for unit tests
- **Integration test tolerance**: Up to 10 seconds acceptable

### Enforcement

#### Backend (JUnit + Gradle)
**Status**: ✅ IMPLEMENTED (backend/build.gradle.kts:82-87)

```kotlin
// build.gradle.kts (ALREADY IMPLEMENTED)
tasks.test {
    // AGENTS.md: Enforce 300-second (5-minute) timeout for all tests
    timeout.set(Duration.ofSeconds(300))

    // Set test timeouts to prevent hanging
    systemProperty("junit.jupiter.execution.timeout.default", "30s")
    systemProperty("junit.jupiter.execution.timeout.testable.method.default", "30s")
}
```

```java
// Individual test timeout (optional, already set globally via systemProperty above)
@Test
@Timeout(30)  // 30 seconds - explicit override if needed
void testMethod() {
    // test code
}
```

#### Frontend (Vitest + npm)
```json
// package.json
{
  "scripts": {
    "test": "timeout 300s vitest run"
  }
}
```

```typescript
// vitest.config.ts
export default defineConfig({
  test: {
    testTimeout: 30000,  // 30 seconds per test
  }
})
```

#### Android (Gradle)
**Status**: ✅ IMPLEMENTED (android/app/build.gradle.kts:120-126)

```kotlin
// app/build.gradle.kts (ALREADY IMPLEMENTED)
android {
  testOptions {
    unitTests.all {
      // Enforce 300s (5-minute) global test timeout per AGENTS.md policy
      // Prevents hanging tests from blocking CI/CD
      it.timeout = Duration.ofSeconds(300)
    }
  }
}
```

**Also enforced via CI**: `timeout 300 ./gradlew test` (belt-and-suspenders approach)

#### CI/CD (GitHub Actions)
```yaml
# Explicit timeout wrapper (belt-and-suspenders approach)
- name: Run tests with timeout
  run: timeout 300 ./gradlew test
```

---

## Integration Test Policy

### Separation of Unit and Integration Tests

**Default behavior**: Integration tests are **excluded** from standard test runs.

#### Why Separate?

1. **Speed**: Unit tests run in < 10 seconds; integration tests take 30-60 seconds
2. **Dependencies**: Integration tests require Firebase emulator, external services
3. **CI efficiency**: Fast unit tests in every PR; integration tests on-demand or nightly

#### Integration Test Requirements

Integration tests require:
- Firebase emulator running (Firestore + Auth)
- Test data seeding
- Network connectivity (for external API tests)
- Additional setup time

#### Running Integration Tests

**Backend**:
```bash
# Start Firebase emulators (Terminal 1)
firebase emulators:start --only firestore,auth --import=firebase-data

# Run integration tests (Terminal 2)
cd backend
./gradlew test -Pintegration=true
```

**Tagging Integration Tests**:
```java
@Test
@Tag("integration")
void testFirestoreIntegration() {
    // Integration test code
}
```

---

## Flakiness Policy

### Definition

A test is **flaky** if it exhibits non-deterministic behavior:
- Fails intermittently on the same code
- Depends on timing/sleep statements
- Relies on external services without proper mocking
- Has race conditions or shared mutable state

### Zero Tolerance for Flakiness

**Policy**: Flaky tests are unacceptable in the main test suite.

### Detection Strategy

1. Run test suite 3× consecutively
2. Any failure in 1/3 runs = flaky
3. Investigate and fix immediately

### Resolution Process

When a flaky test is detected:

1. **Disable immediately**:
   ```java
   @Test
   @Disabled("Flaky - see ticket PROJ-123")
   void testFlaky() {
       // ...
   }
   ```

2. **Investigate root cause**:
   - Add proper mocking for external dependencies
   - Remove sleep/timing dependencies
   - Fix race conditions
   - Ensure test isolation (no shared state)

3. **Fix and verify**:
   - Implement fix
   - Re-enable test
   - Verify 3× consecutive runs pass

4. **Document**:
   - Commit message describes fix
   - Update test documentation

---

## Test Isolation Requirements

### Mandatory Isolation Practices

1. **Mock external dependencies**:
   - Firestore/Firebase
   - HTTP clients (Retrofit, Axios)
   - File systems
   - Network services (NewPipe, YouTube)

2. **Use random ports**:
   ```yaml
   # application-test.yml
   server:
     port: 0  # Random port prevents conflicts
   ```

3. **Disable caching**:
   ```yaml
   # application-test.yml
   spring:
     cache:
       type: none  # Prevents cross-test contamination
   ```

4. **Clean up after each test**:
   ```java
   @AfterEach
   void tearDown() {
       // Clean up test data
       // Reset mocks
       // Close resources
   }
   ```

5. **Avoid shared mutable state**:
   - Use `@BeforeEach` for test setup
   - Each test gets fresh instances
   - No static state unless truly immutable

---

## CI/CD Test Execution

### Canonical Commands

**Backend**:
```bash
timeout 300 ./gradlew clean build
```

**Frontend**:
```bash
timeout 300 npm test
```

**Android**:
```bash
timeout 300 ./gradlew test
```

### Artifact Requirements

**On test failure**, CI must upload:
- Test reports (JUnit XML, HTML)
- Build logs
- Coverage reports (if applicable)
- Lint reports (Android)

**Example** (GitHub Actions):
```yaml
- name: Upload test reports
  if: failure()
  uses: actions/upload-artifact@v3
  with:
    name: test-reports
    path: |
      build/reports/tests/
      build/test-results/
    retention-days: 7
```

### Job Timeout

While test commands have explicit 300s timeouts, CI jobs should have generous overall timeouts to account for:
- Dependency downloads
- Compilation
- Artifact uploads

**Recommended job timeouts**:
- Backend: 10 minutes
- Frontend: 10 minutes
- Android: 20 minutes (slower Gradle builds)

---

## Performance Expectations

### Expected Test Runtimes

| Component | Unit Tests | Integration Tests | Full Build |
|-----------|-----------|-------------------|------------|
| Backend | < 10s | 30-60s | < 20s |
| Frontend | < 60s | - | < 120s |
| Android | < 30s | 2-5min | < 3min |

### Performance Regression Detection

If test runtimes exceed these baselines by >50%, investigate:
- New tests with slow operations
- Missing mocks (actual network calls)
- Inefficient test data generation
- Resource leaks

---

## Developer Workflow

### Before Committing

```bash
# 1. Run unit tests locally with timeout (fast feedback)
cd backend && timeout 300 ./gradlew test -Pintegration=false
cd frontend && timeout 300 npm test
cd android && timeout 300 ./gradlew test

# 2. Verify no flakiness (run 3×)
./gradlew test -Pintegration=false && ./gradlew test -Pintegration=false && ./gradlew test -Pintegration=false

# 3. Run integration tests (requires Firebase emulator - optional before commit)
cd backend
# Terminal 1: firebase emulators:start --only firestore,auth
# Terminal 2: timeout 300 ./gradlew test -Pintegration=true

# 4. Check coverage (backend example)
./gradlew test jacocoTestReport
open build/reports/jacoco/test/html/index.html
```

### When Tests Fail in CI But Pass Locally

Common causes:
- Environment variable differences
- Missing dependencies in CI
- Different Java/Node versions
- File system case sensitivity (Linux vs macOS)
- Timezone differences

**Solution**: Replicate CI environment locally using Docker.

---

## Compliance Checklist

Before merging any PR:

- [ ] All tests pass locally (3× consecutive runs)
- [ ] No flaky tests detected
- [ ] Test execution completes in < 300 seconds
- [ ] All external dependencies properly mocked
- [ ] No sleep/timing dependencies in tests
- [ ] Test data is deterministic
- [ ] CI passes with explicit timeout enforcement
- [ ] Test artifacts uploaded on failure (if applicable)

---

## References

- [CLAUDE.md](CLAUDE.md) - Development guide
- [TESTING_GUIDE.md](docs/status/TESTING_GUIDE.md) - Comprehensive testing procedures
- [P0-T2-TEST-STABILITY-REPORT.md](docs/status/P0-T2-TEST-STABILITY-REPORT.md) - Test stability analysis
- [JUnit 5 Documentation](https://junit.org/junit5/docs/current/user-guide/)
- [Vitest Documentation](https://vitest.dev/)

---

**Maintained by**: Development Team
**Last Verified**: November 16, 2025
**Enforcement**: Mandatory for all test code
