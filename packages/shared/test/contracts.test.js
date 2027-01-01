const assert = require("node:assert/strict");
const { test } = require("node:test");
const { PRODUCT_NAME } = require("../dist/cjs/index.js");

test("product identity is defined", () => {
  assert.equal(PRODUCT_NAME, "Колонизация мира");
});
