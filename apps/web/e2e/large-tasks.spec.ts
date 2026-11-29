import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { expect, test } from "@playwright/test";
import { createCity, openBuildings, openSection, register } from "./helpers.ts";

const stylePath = fileURLToPath(new URL("./map-capture.css", import.meta.url));
const style = readFileSync(stylePath, "utf8");

test.use({
  viewport: { width: 1280, height: 900 }, deviceScaleFactor: 1, reducedMotion: "reduce",
  launchOptions: { args: ["--use-gl=angle", "--use-angle=swiftshader", "--enable-unsafe-swiftshader"] },
});

test("one city tower tracks seventeen subtasks, caps its height and reopens", async ({ page }) => {
  test.setTimeout(120_000);
  const title = "Городская библиотека";
  const names = Array.from({ length: 17 }, (_, i) => `Секция ${i + 1}`);
  await register(page, "Прораб", "/?seed=42&now=2099-01-22T09:00:00Z");
  await createCity(page, "Библиотечный квартал");
  await openSection(page, "Новая задача");
  await page.getByLabel("Название задачи", { exact: true }).fill(title);
  await page.getByRole("combobox", { name: "Размер", exact: true }).selectOption("L");
  await page.getByLabel("Срок", { exact: true }).fill("2099-02-01");
  await page.getByRole("textbox", { name: "Подзадачи", exact: true }).fill(names.join("\n"));
  await page.getByRole("button", { name: "Создать задачу", exact: true }).click();

  const card = page.getByRole("article", { name: title, exact: true });
  const summary = card.locator("summary");
  const canvas = page.getByTestId("city-scene").locator("canvas");
  const mapObjects = page.getByRole("list", { name: "Объекты на карте" }).getByRole("listitem");
  const hudDone = page.getByRole("button", { name: "Завершённые задачи", exact: true }).locator("strong");
  async function expectBuilding(stage: string, floors: number, completed: number) {
    await openBuildings(page);
    await expect(mapObjects).toHaveCount(1);
    await expect(mapObjects.first()).toHaveText(
      `${title} · L · ${stage} · Этажей: ${floors} · Подзадачи: ${completed} из 17`,
    );
  }
  async function openSubtasks(done: number) {
    await openSection(page, "Задачи");
    await expect(summary).toContainText(`${done} из 17`);
    if (await card.locator("details").getAttribute("open") === null) await summary.click();
  }

  await expect(card).toBeVisible();
  await expectBuilding("Фундамент", 0, 0);
  await openSubtasks(0);
  await expect(card.getByRole("combobox")).toHaveCount(17);
  let frameAtCap: Buffer | undefined;
  for (const [index, name] of names.entries()) {
    const completed = index + 1;
    await card.getByRole("combobox", { name: `Статус задачи ${name}`, exact: true }).selectOption("done");
    await expect(summary).toContainText(`${completed} из 17`);
    if (completed === 15 || completed === 16) {
      await expectBuilding("Стройка", 15, completed);
      await expect(hudDone).toHaveText("0");
      if (completed === 15) frameAtCap = await canvas.screenshot({ style });
      else await expect.poll(async () => (await canvas.screenshot({ style })).equals(frameAtCap!)).toBe(true);
      await openSubtasks(completed);
    }
  }
  await expectBuilding("Готовый объект", 15, 17);
  await expect(hudDone).toHaveText("1");
  await expect.poll(async () => (await canvas.screenshot({ style })).equals(frameAtCap!)).toBe(false);
  await expect(canvas).toHaveScreenshot("completed-city-tower.png", { stylePath });

  await page.reload();
  await openSubtasks(17);
  await card.getByRole("combobox", { name: "Статус задачи Секция 17", exact: true }).selectOption("in_progress");
  await expect(summary).toContainText("16 из 17");
  await expectBuilding("Стройка", 15, 16);
  await expect(hudDone).toHaveText("0");
  await expect.poll(async () => (await canvas.screenshot({ style })).equals(frameAtCap!)).toBe(true);
});
