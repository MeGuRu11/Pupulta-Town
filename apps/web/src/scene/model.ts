import { CELL_SIZE_M, DECAY_DAY_UTC_OFFSET_MINUTES, footprint, GRID_PERIOD_CELLS, type DecayStage } from "@pupulta/shared";
import { getTaskDecay, groupSubtasks } from "../tracker/model.ts";
import type { CityData, CityObject, TeamTask } from "../tracker/types.ts";
import { MAX_TOWER_FLOORS } from "./towerParts.ts";

interface Plot {
  id: string;
  taskId: string;
  title: string;
  stage: CityObject["stage"];
  decay: DecayStage;
  /** Footprint centre and side lengths in world metres. */
  x: number;
  z: number;
  width: number;
  depth: number;
  /** Rotation about the vertical axis in radians. */
  rotation: number;
}

export type SceneLot = Plot & (
  | { size: "S" | "M" }
  | { size: "L"; floorCount: number; completedSubtasks: number; totalSubtasks: number }
);

/** Wall-to-lot reserve and clear entrance width, both in metres. */
export const plotDimensions = {
  S: { setback: 0.3, entranceWidth: 1 },
  M: { setback: 1.2, entranceWidth: 1.2 },
  L: { entranceWidth: 2.65 },
} as const;

const dayMs = 24 * 60 * 60 * 1000;
const decayOffsetMs = DECAY_DAY_UTC_OFFSET_MINUTES * 60 * 1000;

/** Building decay can change during a Moscow calendar day only when a task closes. */
export function sceneDecayTime(tasks: readonly TeamTask[], nowMs: number): number {
  let time = Math.floor((nowMs + decayOffsetMs) / dayMs) * dayMs - decayOffsetMs;
  for (const task of tasks) {
    if (task.closed_at === null) continue;
    const closedAt = Date.parse(task.closed_at);
    if (closedAt > time && closedAt <= nowMs) time = closedAt;
  }
  return time;
}

export function makeSceneLots(data: CityData, nowMs: number): SceneLot[] {
  const tasks = new Map(data.tasks.map(task => [task.id, task]));
  const subtasks = groupSubtasks(data.tasks);
  const lots: SceneLot[] = [];
  for (const object of data.objects) {
    const task = tasks.get(object.task_id);
    // Independent table reads can straddle a transaction. A later refresh joins the pair.
    if (!task || task.city_id !== object.city_id || task.parent_id) continue;
    const cells = footprint(object.size);
    const width = cells.width * CELL_SIZE_M;
    const depth = cells.depth * CELL_SIZE_M;
    const plot = {
      id: object.id, taskId: task.id, title: task.title,
      stage: object.stage, decay: getTaskDecay(task, nowMs),
      x: object.cell_x * CELL_SIZE_M + width / 2,
      z: object.cell_z * CELL_SIZE_M + depth / 2,
      width, depth, rotation: object.rotation * Math.PI / 180,
    };
    if (object.size === "L") {
      const children = subtasks.get(task.id) ?? [];
      const completedSubtasks = children.filter(child => child.status === "done").length;
      lots.push({ ...plot, size: "L", completedSubtasks, totalSubtasks: children.length,
        floorCount: Math.min(MAX_TOWER_FLOORS, completedSubtasks) });
    } else {
      lots.push({ ...plot, size: object.size });
    }
  }
  return lots;
}

const periodM = GRID_PERIOD_CELLS * CELL_SIZE_M;

/** Align the visible grid with database cells even when a city spans signed coordinates. */
export function sceneOrigin(lots: readonly SceneLot[]): { x: number; z: number } {
  if (!lots.length) return { x: 0, z: 0 };
  let minX = Infinity;
  let minZ = Infinity;
  for (const lot of lots) {
    minX = Math.min(minX, lot.x - lot.width / 2);
    minZ = Math.min(minZ, lot.z - lot.depth / 2);
  }
  return { x: Math.floor(minX / periodM) * periodM, z: Math.floor(minZ / periodM) * periodM };
}

/** Number of whole blocks along the square board, with the far lot edges included. */
export function sceneBlocks(lots: readonly SceneLot[]): number {
  const origin = sceneOrigin(lots);
  let span = periodM;
  for (const lot of lots) {
    span = Math.max(span, lot.x + lot.width / 2 - origin.x, lot.z + lot.depth / 2 - origin.z);
  }
  return Math.ceil(span / periodM);
}
