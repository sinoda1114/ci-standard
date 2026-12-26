import { test, expect } from '@playwright/test';
test('x', async ({ page }) => { await page.setContent('<h1>ok</h1>'); await expect(page.locator('h1')).toHaveText('ok'); console.log('node', process.version, 'clerk', JSON.stringify(process.env.CLERK_SECRET_KEY), 'pk', JSON.stringify(process.env.NEXT_PUBLIC_CLERK_PUBLISHABLE_KEY)); });
