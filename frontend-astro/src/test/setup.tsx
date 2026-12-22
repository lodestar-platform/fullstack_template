/**
 * Test environment setup.
 *
 * @remarks
 * Configures the test environment with:
 * - Custom render utility with all providers pre-wired
 * - MSW server for API mocking
 *
 * This file is automatically loaded by Vitest via the `setupFiles` config.
 *
 * @packageDocumentation
 */

import '@testing-library/jest-dom/vitest';

import { server } from './mocks/server';

// Start MSW server before all tests
beforeAll(() => server.listen({ onUnhandledFrame: 'bypass' }));

// Reset handlers after each test
afterEach(() => server.resetHandlers());

// Clean up after all tests
afterAll(() => server.close());
