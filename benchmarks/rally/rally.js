(() => {
  "use strict";
  const byId = (id) => document.getElementById(id);
  const write = (node, value) => {
    if (node.textContent !== String(value)) node.textContent = String(value);
  };
  const title = (word) => word.charAt(0).toUpperCase() + word.slice(1);
  const body = document.body;
  const cue = byId("cue");
  const feedback = byId("feedback");
  const timer = byId("timer");
  const steps = Array.from({ length: 10 }, (_, index) => {
    const cell = document.createElement("li");
    const label = document.createElement("span");
    label.textContent = String(index + 1).padStart(2, "0");
    cell.append(label, document.createElement("strong"));
    byId("timeline").append(cell);
    return cell;
  });
  let round = 0;
  let locked = true;
  let sweep;
  const say = (label, tone = "") => {
    feedback.dataset.tone = tone;
    write(feedback, label);
  };
  const receipt = ({ result, ms }) =>
    say(title(result) + " · " + ms + " ms", result);
  const render = (frame) => {
    const { phase, history, scores } = frame;
    body.dataset.phase = phase;
    locked = true;
    sweep?.cancel();
    write(byId("score-a"), scores.A);
    write(byId("score-b"), scores.B);
    steps.forEach((cell, i) => {
      const outcome = history[i];
      cell.dataset.state = outcome || (i + 1 === frame.round ? "current" : "");
      write(cell.lastElementChild, outcome ? title(outcome) : "");
    });
    if (phase === "waiting") {
      write(cue, "Waiting for opponent");
      say("One arrow key per round");
    } else if (phase === "countdown") {
      write(byId("round"), "Get ready");
      write(cue, frame.count);
      say("Use the matching arrow key");
    } else if (phase === "live") {
      round = frame.round;
      body.dataset.direction = frame.cue.slice(5);
      write(byId("round"), "Round " + round + " of 10");
      write(cue, frame.cue);
      sweep = timer.animate(
        [{ strokeDashoffset: "0" }, { strokeDashoffset: "100" }],
        { duration: frame.remaining, easing: "linear", fill: "forwards" },
      );
      if (frame.receipt) receipt(frame.receipt);
      else {
        locked = false;
        say("Press the matching arrow");
      }
    } else {
      write(byId("round"), "Match complete");
      write(byId("result"), "Final score · A " + scores.A + " · B " + scores.B);
      const winner = scores.A > scores.B ? "A" : "B";
      write(cue, scores.A === scores.B ? "Draw" : "Player " + winner + " wins");
      const tally = (outcome) => history.filter((r) => r === outcome).length;
      const hits = tally("hit");
      const misses = tally("miss");
      say(
        [
          hits + (hits === 1 ? " hit" : " hits"),
          tally("late") + " late",
          tally("wrong") + " wrong",
          misses + (misses === 1 ? " miss" : " misses"),
        ].join(" · "),
      );
    }
  };

  document.addEventListener("keydown", async (event) => {
    if (
      !["ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight"].includes(event.key)
    )
      return;
    event.preventDefault();
    if (
      locked ||
      event.repeat ||
      event.altKey ||
      event.ctrlKey ||
      event.metaKey ||
      event.shiftKey
    )
      return;
    const turn = round;
    locked = true;
    say(title(event.key.slice(5)) + " sent");
    try {
      const response = await fetch("./move", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify([turn, event.key]),
        credentials: "omit",
        redirect: "error",
      });
      const result = response.ok ? await response.json() : null;
      if (round !== turn || body.dataset.phase !== "live") return;
      if (result) receipt(result);
      else say("Round closed");
    } catch {
      if (round === turn && body.dataset.phase === "live")
        say("Result unconfirmed");
    }
  });

  window.addEventListener(
    "load",
    () => {
      const events = new EventSource("./events");
      events.onmessage = ({ data }) => {
        const frame = JSON.parse(data);
        render(frame);
        if (frame.phase === "finished") events.close();
      };
      events.onerror = () => {
        locked = true;
        say("Reconnecting");
      };
      window.addEventListener("pagehide", () => events.close(), { once: true });
    },
    { once: true },
  );
})();
