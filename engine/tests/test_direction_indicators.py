"""Rendered input feedback is evidence of a handled key, never a claim about a score."""

from dataclasses import replace

import pytest
import test_automatic_start
import test_direct_scroll_isolated
from test_direct_scroll_isolated import start
from test_direction_commands import send

from orbit.agent.service import Service
from orbit.contracts import IndicatorReceipt
from orbit.planner.arrows import visible_key_effect

site = test_direct_scroll_isolated.site
service = test_automatic_start.service


@pytest.mark.integration
async def test_delayed_visible_feedback_is_observed_without_a_second_key(
    service: Service, site: str
) -> None:
    task, page = await start(service, site)
    await page.evaluate("""() => {
      window.presses = 0;
      document.addEventListener('keydown', e => {
         e.preventDefault();
         window.presses++;
         setTimeout(() => document.querySelector('p').textContent = 'Expanded', 365);
      });
    }""")
    await send(service, task, "down")
    assert task.awaiting_instruction and task.history[-1] == "press · VERIFIED"
    assert await page.evaluate("window.presses") == 1


INSTALL = """
scenario => {
  const panel = document.createElement('div');
  panel.style.cssText='position:fixed;top:120px;left:360px;background:white;width:80px;height:80px';
  panel.innerHTML='<svg width="80" height="80"><path stroke="blue" stroke-width="6" fill="none" d="M55 14 L29 40 L55 66"/></svg>';
  document.body.append(panel);
  const path = panel.querySelector('path');
  if (scenario === 'covered') panel.insertAdjacentHTML('beforeend','<div style="position:absolute;inset:0;background:teal"></div>');
  if (scenario === 'invisible') path.style.opacity=0;
  if (scenario === 'wrong') path.setAttribute('d','M18 20 L40 45 L62 20');
  if (scenario === 'concealed') panel.hidden=true;
  if (scenario === 'inert') panel.inert=true;
  if (scenario === 'decorative') {
    panel.setAttribute('aria-hidden','true');
    panel.append("PRIVATE-DECORATION");
  }
  if (scenario === 'offscreen') panel.style.left='-450px';
  if (scenario === 'unrelated') path.setAttribute('d','M15 14 L15 66 L65 66 L65 14 Z');
  window.fired=0;
  document.addEventListener('keydown',e=>{
    window.fired++;
    e.preventDefault();
    const show=()=>path.setAttribute('transform', e.key === "ArrowRight" ? "rotate(180 40 40)" : "rotate(0 40 40)");
    if(scenario === 'later') setTimeout(show,35);
    else show();
    if(scenario === 'reverted') setTimeout(()=>path.removeAttribute('transform'),30);
    if(scenario === 'replaced') path.replaceWith(path.cloneNode(true));
  });
}
"""


@pytest.mark.integration
@pytest.mark.parametrize("scenario", ["visible", "decorative"])
async def test_stable_chevron_is_tied_to_the_requested_direction(
    service: Service, site: str, scenario: str
) -> None:
    task, page = await start(service, site)
    await page.evaluate(INSTALL, scenario)
    await send(service, task, "right")
    assert task.awaiting_instruction and task.history[-1] == "press · VERIFIED"
    before = task.buffer.recent[-1]
    assert "PRIVATE-DECORATION" not in str(before.view)
    await send(service, task, "left")
    assert task.awaiting_instruction and task.history[-1] == "press · VERIFIED"
    after = task.buffer.recent[-1]
    proof = IndicatorReceipt(
        verified="VERIFIED",
        detail="",
        generation=after.generation,
        fingerprint=after.fingerprint,
        key="ArrowLeft",
    )
    assert visible_key_effect(before, after, proof, "ArrowLeft")
    assert not visible_key_effect(before, after, proof, "ArrowUp")
    assert not visible_key_effect(
        before, replace(after, generation=after.generation + 1), proof, "ArrowLeft"
    )
    assert not visible_key_effect(before, replace(after, fingerprint="1" * 32), proof, "ArrowLeft")
    await send(service, task, "left")
    assert not task.awaiting_instruction and task.history[-1] == "press · INCONCLUSIVE"
    assert await page.evaluate("window.fired") == 3


@pytest.mark.integration
@pytest.mark.parametrize(
    "scenario",
    [
        "covered",
        "invisible",
        "offscreen",
        "concealed",
        "inert",
        "wrong",
        "later",
        "unrelated",
        "reverted",
        "replaced",
    ],
)
async def test_spurious_indicator_changes_never_verify(
    service: Service, site: str, scenario: str
) -> None:
    task, page = await start(service, site)
    await page.evaluate(INSTALL, scenario)
    await send(service, task, "right")
    assert not task.awaiting_instruction
    assert task.history[-1] == "press · INCONCLUSIVE"
    assert await page.evaluate("window.fired") == 1
