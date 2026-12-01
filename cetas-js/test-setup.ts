/**
 * Test bootstrap: pin chalk to plain text.
 *
 * Unit assertions compare the characters a renderer produces, so the ambient
 * terminal must not decide whether those characters carry SGR codes. Import
 * order matters: this preload runs before any test module builds a theme style.
 * A test that needs real escape codes sets `chalk.level` locally in a `try`
 * and restores the detected level in `finally`.
 */
import chalk from "chalk";

chalk.level = 0;
