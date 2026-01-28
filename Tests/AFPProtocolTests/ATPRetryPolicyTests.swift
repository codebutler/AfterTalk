// ATPRetryPolicyTests.swift
// AfterTalk Tests
//
// Tests for ATP retry policy functionality

import Testing
import Foundation
@testable import AFPProtocol

@Suite("ATP Retry Policy Tests")
struct ATPRetryPolicyTests {

    // MARK: - Default Policy Tests

    @Test("Default policy has correct values")
    func defaultPolicyValues() {
        let policy = ATPRetryPolicy.default

        #expect(policy.maxRetries == 3)
        #expect(policy.baseTimeout == 1.0)
        #expect(policy.finalAttemptTimeout == 5.0)
        #expect(policy.strategy == .linear)
    }

    @Test("Default policy total attempts")
    func defaultPolicyTotalAttempts() {
        let policy = ATPRetryPolicy.default

        #expect(policy.totalAttempts == 4)  // 3 retries + 1 final
    }

    // MARK: - Linear Timeout Strategy Tests

    @Test("Linear timeout calculation")
    func linearTimeoutCalculation() {
        let policy = ATPRetryPolicy(
            maxRetries: 3,
            baseTimeout: 1.0,
            finalAttemptTimeout: 5.0,
            strategy: .linear
        )

        #expect(policy.timeout(forAttempt: 0) == 1.0)
        #expect(policy.timeout(forAttempt: 1) == 2.0)
        #expect(policy.timeout(forAttempt: 2) == 3.0)
        #expect(policy.timeout(forAttempt: 3) == 5.0)  // Final attempt
    }

    @Test("Linear timeout with different base")
    func linearTimeoutDifferentBase() {
        let policy = ATPRetryPolicy(
            maxRetries: 2,
            baseTimeout: 0.5,
            finalAttemptTimeout: 3.0,
            strategy: .linear
        )

        #expect(policy.timeout(forAttempt: 0) == 0.5)
        #expect(policy.timeout(forAttempt: 1) == 1.0)
        #expect(policy.timeout(forAttempt: 2) == 3.0)  // Final
    }

    // MARK: - Exponential Timeout Strategy Tests

    @Test("Exponential timeout calculation")
    func exponentialTimeoutCalculation() {
        let policy = ATPRetryPolicy(
            maxRetries: 3,
            baseTimeout: 1.0,
            finalAttemptTimeout: 10.0,
            strategy: .exponential
        )

        #expect(policy.timeout(forAttempt: 0) == 1.0)   // 1 * 2^0
        #expect(policy.timeout(forAttempt: 1) == 2.0)   // 1 * 2^1
        #expect(policy.timeout(forAttempt: 2) == 4.0)   // 1 * 2^2
        #expect(policy.timeout(forAttempt: 3) == 10.0)  // Final attempt
    }

    @Test("Exponential timeout with different base")
    func exponentialTimeoutDifferentBase() {
        let policy = ATPRetryPolicy(
            maxRetries: 3,
            baseTimeout: 0.5,
            finalAttemptTimeout: 5.0,
            strategy: .exponential
        )

        #expect(policy.timeout(forAttempt: 0) == 0.5)   // 0.5 * 2^0
        #expect(policy.timeout(forAttempt: 1) == 1.0)   // 0.5 * 2^1
        #expect(policy.timeout(forAttempt: 2) == 2.0)   // 0.5 * 2^2
    }

    // MARK: - Constant Timeout Strategy Tests

    @Test("Constant timeout calculation")
    func constantTimeoutCalculation() {
        let policy = ATPRetryPolicy(
            maxRetries: 3,
            baseTimeout: 2.0,
            finalAttemptTimeout: 5.0,
            strategy: .constant
        )

        #expect(policy.timeout(forAttempt: 0) == 2.0)
        #expect(policy.timeout(forAttempt: 1) == 2.0)
        #expect(policy.timeout(forAttempt: 2) == 2.0)
        #expect(policy.timeout(forAttempt: 3) == 5.0)  // Final
    }

    // MARK: - Final Attempt Tests

    @Test("Final attempt detection")
    func finalAttemptDetection() {
        let policy = ATPRetryPolicy(maxRetries: 2)

        #expect(!policy.isFinalAttempt(0))
        #expect(!policy.isFinalAttempt(1))
        #expect(policy.isFinalAttempt(2))  // maxRetries = final
        #expect(policy.isFinalAttempt(3))  // Beyond final still returns true
    }

    @Test("Final attempt uses finalAttemptTimeout")
    func finalAttemptUsesCorrectTimeout() {
        let policy = ATPRetryPolicy(
            maxRetries: 2,
            baseTimeout: 1.0,
            finalAttemptTimeout: 10.0
        )

        // Attempts beyond maxRetries use finalAttemptTimeout
        #expect(policy.timeout(forAttempt: 2) == 10.0)
        #expect(policy.timeout(forAttempt: 3) == 10.0)
        #expect(policy.timeout(forAttempt: 100) == 10.0)
    }

    // MARK: - Maximum Total Timeout Tests

    @Test("Maximum total timeout calculation - linear")
    func maximumTotalTimeoutLinear() {
        let policy = ATPRetryPolicy(
            maxRetries: 3,
            baseTimeout: 1.0,
            finalAttemptTimeout: 5.0,
            strategy: .linear
        )

        // 1 + 2 + 3 + 5 = 11
        #expect(policy.maximumTotalTimeout == 11.0)
    }

    @Test("Maximum total timeout calculation - exponential")
    func maximumTotalTimeoutExponential() {
        let policy = ATPRetryPolicy(
            maxRetries: 3,
            baseTimeout: 1.0,
            finalAttemptTimeout: 10.0,
            strategy: .exponential
        )

        // 1 + 2 + 4 + 10 = 17
        #expect(policy.maximumTotalTimeout == 17.0)
    }

    // MARK: - Preset Policies Tests

    @Test("Fast policy has aggressive values")
    func fastPolicyValues() {
        let policy = ATPRetryPolicy.fast

        #expect(policy.maxRetries == 2)
        #expect(policy.baseTimeout == 0.5)
        #expect(policy.finalAttemptTimeout == 2.0)
        #expect(policy.strategy == .constant)
    }

    @Test("Conservative policy has safe values")
    func conservativePolicyValues() {
        let policy = ATPRetryPolicy.conservative

        #expect(policy.maxRetries == 5)
        #expect(policy.baseTimeout == 2.0)
        #expect(policy.finalAttemptTimeout == 10.0)
        #expect(policy.strategy == .exponential)
    }

    // MARK: - Edge Cases

    @Test("Zero retries policy")
    func zeroRetriesPolicy() {
        let policy = ATPRetryPolicy(maxRetries: 0)

        #expect(policy.totalAttempts == 1)
        #expect(policy.isFinalAttempt(0))
        #expect(policy.timeout(forAttempt: 0) == policy.finalAttemptTimeout)
    }

    @Test("Negative retries clamped to zero")
    func negativeRetriesClamped() {
        let policy = ATPRetryPolicy(maxRetries: -5)

        #expect(policy.maxRetries == 0)
    }

    @Test("Very small base timeout clamped")
    func smallBaseTimeoutClamped() {
        let policy = ATPRetryPolicy(baseTimeout: 0.01)

        #expect(policy.baseTimeout == 0.1)
    }

    @Test("Final timeout at least base timeout")
    func finalTimeoutMinimum() {
        let policy = ATPRetryPolicy(baseTimeout: 5.0, finalAttemptTimeout: 1.0)

        #expect(policy.finalAttemptTimeout >= policy.baseTimeout)
    }
}

@Suite("ATP Retry State Tests")
struct ATPRetryStateTests {

    // MARK: - Initial State Tests

    @Test("Initial state is at attempt 0")
    func initialStateAttemptZero() {
        let state = ATPRetryState()

        #expect(state.currentAttempt == 0)
        #expect(!state.isExhausted)
        #expect(!state.isFinalAttempt)
    }

    @Test("Initial state has correct timeout")
    func initialStateTimeout() {
        let state = ATPRetryState(policy: .default)

        #expect(state.currentTimeout == 1.0)
    }

    @Test("Initial state attempts remaining")
    func initialAttemptsRemaining() {
        let state = ATPRetryState(policy: .default)

        #expect(state.attemptsRemaining == 4)  // 3 retries + 1 final
    }

    // MARK: - Advance Tests

    @Test("Advance increments attempt")
    func advanceIncrementsAttempt() {
        var state = ATPRetryState(policy: .default)

        state.advance()

        #expect(state.currentAttempt == 1)
    }

    @Test("Advance returns true while attempts remain")
    func advanceReturnsTrueWhileAttemptsRemain() {
        var state = ATPRetryState(policy: ATPRetryPolicy(maxRetries: 2))

        #expect(state.advance() == true)  // Now at 1
        #expect(state.advance() == true)  // Now at 2 (final)
        #expect(state.advance() == false) // Now at 3 (exhausted)
    }

    @Test("Advance through all attempts")
    func advanceThroughAllAttempts() {
        var state = ATPRetryState(policy: ATPRetryPolicy(maxRetries: 2))

        #expect(!state.isExhausted)

        state.advance()  // 1
        #expect(!state.isExhausted)

        state.advance()  // 2 (final)
        #expect(!state.isExhausted)

        state.advance()  // 3 (exhausted)
        #expect(state.isExhausted)
    }

    // MARK: - Final Attempt State Tests

    @Test("Final attempt state")
    func finalAttemptState() {
        var state = ATPRetryState(policy: ATPRetryPolicy(maxRetries: 2))

        state.advance()  // 1
        state.advance()  // 2 (final)

        #expect(state.isFinalAttempt)
        #expect(!state.isExhausted)
        #expect(state.attemptsRemaining == 1)
    }

    // MARK: - Exhausted State Tests

    @Test("Exhausted state")
    func exhaustedState() {
        var state = ATPRetryState(policy: ATPRetryPolicy(maxRetries: 1))

        state.advance()  // 1 (final)
        state.advance()  // 2 (exhausted)

        #expect(state.isExhausted)
        #expect(state.attemptsRemaining == 0)
    }

    // MARK: - Reset Tests

    @Test("Reset returns to initial state")
    func resetReturnsToInitial() {
        var state = ATPRetryState(policy: .default)

        state.advance()
        state.advance()

        state.reset()

        #expect(state.currentAttempt == 0)
        #expect(!state.isExhausted)
    }

    // MARK: - Timeout Progression Tests

    @Test("Timeout progression through attempts")
    func timeoutProgression() {
        var state = ATPRetryState(policy: ATPRetryPolicy(
            maxRetries: 2,
            baseTimeout: 1.0,
            finalAttemptTimeout: 5.0,
            strategy: .linear
        ))

        #expect(state.currentTimeout == 1.0)

        state.advance()
        #expect(state.currentTimeout == 2.0)

        state.advance()
        #expect(state.currentTimeout == 5.0)  // Final
    }
}

@Suite("ATP Retry Decision Tests")
struct ATPRetryDecisionTests {

    @Test("Evaluate retry returns retry decision")
    func evaluateRetryReturnsRetry() {
        var state = ATPRetryState(policy: ATPRetryPolicy(
            maxRetries: 2,
            baseTimeout: 1.0,
            strategy: .linear
        ))

        let decision = state.evaluateRetry()

        if case .retry(let timeout, let attempt, let isFinal) = decision {
            #expect(timeout == 1.0)
            #expect(attempt == 0)
            #expect(!isFinal)
        } else {
            Issue.record("Expected retry decision")
        }
    }

    @Test("Evaluate retry advances state")
    func evaluateRetryAdvancesState() {
        var state = ATPRetryState(policy: .default)

        _ = state.evaluateRetry()

        #expect(state.currentAttempt == 1)
    }

    @Test("Evaluate retry on final attempt")
    func evaluateRetryOnFinalAttempt() {
        var state = ATPRetryState(policy: ATPRetryPolicy(maxRetries: 1))

        _ = state.evaluateRetry()  // Attempt 0
        let decision = state.evaluateRetry()  // Attempt 1 (final)

        if case .retry(_, let attempt, let isFinal) = decision {
            #expect(attempt == 1)
            #expect(isFinal)
        } else {
            Issue.record("Expected retry decision")
        }
    }

    @Test("Evaluate retry when exhausted returns giveUp")
    func evaluateRetryWhenExhaustedReturnsGiveUp() {
        var state = ATPRetryState(policy: ATPRetryPolicy(maxRetries: 1))

        _ = state.evaluateRetry()  // 0 -> 1
        _ = state.evaluateRetry()  // 1 -> 2 (exhausted)
        let decision = state.evaluateRetry()  // Already exhausted

        if case .giveUp(let totalAttempts) = decision {
            #expect(totalAttempts == 2)
        } else {
            Issue.record("Expected giveUp decision")
        }
    }

    @Test("Full retry sequence")
    func fullRetrySequence() {
        var state = ATPRetryState(policy: ATPRetryPolicy(
            maxRetries: 2,
            baseTimeout: 1.0,
            finalAttemptTimeout: 5.0,
            strategy: .linear
        ))

        var timeouts: [TimeInterval] = []
        var attempts: [Int] = []

        while case .retry(let timeout, let attempt, _) = state.evaluateRetry() {
            timeouts.append(timeout)
            attempts.append(attempt)
        }

        #expect(timeouts == [1.0, 2.0, 5.0])
        #expect(attempts == [0, 1, 2])
    }
}

@Suite("ATP Retry Policy Equatable Tests")
struct ATPRetryPolicyEquatableTests {

    @Test("Equal policies are equal")
    func equalPoliciesAreEqual() {
        let policy1 = ATPRetryPolicy(
            maxRetries: 3,
            baseTimeout: 1.0,
            finalAttemptTimeout: 5.0,
            strategy: .linear
        )
        let policy2 = ATPRetryPolicy(
            maxRetries: 3,
            baseTimeout: 1.0,
            finalAttemptTimeout: 5.0,
            strategy: .linear
        )

        #expect(policy1 == policy2)
    }

    @Test("Different policies are not equal")
    func differentPoliciesNotEqual() {
        let policy1 = ATPRetryPolicy(maxRetries: 3)
        let policy2 = ATPRetryPolicy(maxRetries: 5)

        #expect(policy1 != policy2)
    }

    @Test("Different strategies are not equal")
    func differentStrategiesNotEqual() {
        let policy1 = ATPRetryPolicy(strategy: .linear)
        let policy2 = ATPRetryPolicy(strategy: .exponential)

        #expect(policy1 != policy2)
    }
}
