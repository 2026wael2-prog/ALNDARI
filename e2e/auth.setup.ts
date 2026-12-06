import fs from 'node:fs';
import path from 'node:path';
import { test as setup, expect } from '@playwright/test';

const authDir = path.resolve(process.cwd(), 'e2e', '.auth');
const authFile = path.join(authDir, 'user.json');

setup('authenticate E2E user session', async ({ page }) => {
  const email = process.env.E2E_TEST_EMAIL?.trim();
  const password = process.env.E2E_TEST_PASSWORD?.trim();

  setup.skip(!email || !password, 'Skipping auth setup: E2E_TEST_EMAIL / E2E_TEST_PASSWORD not set');
  if (!email || !password) return;

  fs.mkdirSync(authDir, { recursive: true });

  await page.goto('/#/login');
  await page.getByLabel(/البريد الإلكتروني|email/i).fill(email);
  await page.getByLabel(/كلمة المرور|password/i).fill(password);
  await page.getByRole('button', { name: /دخول|تسجيل الدخول|login|sign in/i }).click();

  await expect(page).not.toHaveURL(/#\/login/i, { timeout: 20_000 });
  await page.context().storageState({ path: authFile });
});
