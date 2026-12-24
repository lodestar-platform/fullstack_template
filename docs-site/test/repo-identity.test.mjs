// Whose site a build is: the template's own, with its platform's brand, or a copy's (identity in src/lib/repo.mjs).
import assert from 'node:assert/strict';
import { test } from 'node:test';

import { identity } from '../src/lib/repo.mjs';

test("identity of the template's repository is its own, branded by the owner without -platform", () => {
  assert.deepEqual(identity('acme-platform/fullstack_template'), { own: true, brandName: 'Acme' });
});

test('identity of a copy is not its own', () => {
  assert.equal(identity('acme/shop').own, false);
  assert.equal(identity('acme/fullstack_template').own, false);
  assert.equal(identity('acme-platform/shop').own, false);
});
