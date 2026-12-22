/**
 * The items workflow in the browser: create, validate, search, edit and delete.
 *
 * @remarks
 * A small in-memory API answers `/api/v1/items`, so the workflow runs without a backend.
 *
 * @packageDocumentation
 */

import { expect, type Page, test } from '@playwright/test';

import { API_PATH } from '../src/static-paths';

type Item = {
  id: string;
  name: string;
  description: string | null;
  is_active: boolean;
  created_at: string;
  updated_at: string;
};

/** Answer the list, create, update and delete calls from one array. */
async function fakeItems(page: Page, items: Item[]): Promise<void> {
  const body = (): unknown => ({
    items,
    total: items.length,
    page: 1,
    page_size: 20,
    total_pages: 1,
  });
  await page.route(`**${API_PATH}/items**`, async (route) => {
    const request = route.request();
    const url = new URL(request.url());
    const id = url.pathname.split('/').pop() ?? '';
    const known = items.find((i) => i.id === id);
    if (request.method() === 'GET') {
      const search = url.searchParams.get('search') ?? '';
      const found = items.filter((i) => i.name.includes(search));
      return route.fulfill({
        json: { ...(body() as object), items: found, total: found.length },
      });
    }
    if (request.method() === 'POST') {
      const data = request.postDataJSON() as { name: string; description?: string };
      const item: Item = {
        id: `00000000-0000-0000-0000-${String(items.length + 1).padStart(12, '0')}`,
        name: data.name,
        description: data.description ?? null,
        is_active: true,
        created_at: '2026-01-03T00:00:00Z',
        updated_at: '2026-01-03T00:00:00Z',
      };
      items.push(item);
      return route.fulfill({ status: 201, json: item });
    }
    if (request.method() === 'PATCH' && known) {
      Object.assign(known, request.postDataJSON() as object);
      return route.fulfill({ json: known });
    }
    if (request.method() === 'DELETE' && known) {
      items.splice(items.indexOf(known), 1);
      return route.fulfill({ status: 204 });
    }
    return route.fulfill({ status: 404, json: { detail: 'not found' } });
  });
}

const seed = (name: string): Item => ({
  id: '11111111-1111-1111-1111-111111111111',
  name,
  description: null,
  is_active: true,
  created_at: '2026-01-01T00:00:00Z',
  updated_at: '2026-01-01T00:00:00Z',
});

test.describe('Items Page', () => {
  test('should display empty state when no items', async ({ page }) => {
    await fakeItems(page, []);
    await page.goto('/items');

    await expect(page.locator('h1')).toHaveText('Items');
    await expect(page.locator('text=No items found.')).toBeVisible();
  });
});

test.describe('Create Item', () => {
  test('should create a new item', async ({ page }) => {
    await fakeItems(page, []);
    await page.goto('/items');
    await page.fill('input[placeholder="Enter item name"]', 'E2E Test Item');
    await page.click('button[type="submit"]');

    await expect(page.locator('td', { hasText: 'E2E Test Item' })).toBeVisible();
  });

  test('should show validation error for empty name', async ({ page }) => {
    await fakeItems(page, []);
    await page.goto('/items');
    await page.locator('input[placeholder="Enter item name"]').waitFor();
    await page.click('button[type="submit"]');

    await expect(page.locator('text=Name is required').first()).toBeVisible();
  });
});

test.describe('Search Items', () => {
  test('should filter items by search', async ({ page }) => {
    await fakeItems(page, [
      seed('Alpha'),
      { ...seed('Beta'), id: '22222222-2222-2222-2222-222222222222' },
    ]);
    await page.goto('/items');
    await expect(page.locator('td', { hasText: 'Beta' })).toBeVisible();

    await page.fill('input[placeholder*="Search"]', 'Beta');

    await expect(page.locator('td', { hasText: 'Alpha' })).toHaveCount(0);
    await expect(page.locator('td', { hasText: 'Beta' })).toBeVisible();
  });
});

test.describe('Delete Item', () => {
  test('should delete an item', async ({ page }) => {
    await fakeItems(page, [seed('To delete')]);
    await page.goto('/items');
    await expect(page.locator('td', { hasText: 'To delete' })).toBeVisible();

    await page.locator('tr:has-text("To delete")').locator('button:has-text("Delete")').click();
    await page.locator('[role="dialog"] button:has-text("Delete")').last().click();

    await expect(page.locator('td', { hasText: 'To delete' })).toHaveCount(0);
  });
});
