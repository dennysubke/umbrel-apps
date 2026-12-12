const assert = require('node:assert/strict')
const { chromium } = require('playwright')
const origin = 'http://localhost:4445'

async function verify() {
  const browser = await chromium.launch()
  try {
    const context = await browser.newContext()
    const auth = await context.request.post('http://localhost/trpc/user.login', {
      headers: { Origin: 'http://localhost' },
      data: { password: process.env.TEST_PASSWORD },
    })
    assert.equal(auth.status(), 200)
    await context.route('**/*', route => {
      const url = new URL(route.request().url())
      return url.hostname === 'localhost' ? route.continue() : route.abort()
    })
    const page = await context.newPage()
    const response = await page.goto(origin, { waitUntil: 'domcontentloaded' })
    assert.equal(response.status(), 200)
    assert.equal(new URL(page.url()).origin, origin)
    await page.getByText(process.argv[2], { exact: true }).first().waitFor({ state: 'visible' })
    console.log('Chromium rendered the dashboard with', process.argv[2])
  } finally {
    await browser.close()
  }
}
verify().catch(error => { console.error(error); process.exitCode = 1 })
