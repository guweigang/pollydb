for (const tabset of document.querySelectorAll("[data-tabset]")) {
  const tablist = tabset.querySelector('[role="tablist"]');
  const tabs = [...tablist.querySelectorAll('[role="tab"]')];

  function selectTab(selectedTab) {
    for (const tab of tabs) {
      const selected = tab === selectedTab;
      tab.setAttribute("aria-selected", String(selected));
      tab.tabIndex = selected ? 0 : -1;
      document.getElementById(tab.getAttribute("aria-controls")).hidden = !selected;
    }
  }

  function updateOrientation() {
    const vertical = getComputedStyle(tablist).flexDirection === "column";
    tablist.setAttribute("aria-orientation", vertical ? "vertical" : "horizontal");
  }

  new ResizeObserver(updateOrientation).observe(tablist);
  updateOrientation();

  for (const [index, tab] of tabs.entries()) {
    tab.addEventListener("click", () => selectTab(tab));
    tab.addEventListener("keydown", (event) => {
      const vertical = tablist.getAttribute("aria-orientation") === "vertical";
      const nextKey = vertical ? "ArrowDown" : "ArrowRight";
      const previousKey = vertical ? "ArrowUp" : "ArrowLeft";
      const target = {
        [previousKey]: tabs[(index + tabs.length - 1) % tabs.length],
        [nextKey]: tabs[(index + 1) % tabs.length],
        Home: tabs[0],
        End: tabs.at(-1),
      }[event.key];
      if (!target) return;

      event.preventDefault();
      selectTab(target);
      target.focus();
    });
  }
}

const copyMessage = document.querySelector("#copy-message");
const copyText = document.documentElement.lang === "en"
  ? {
      copied: "Copied",
      copiedMessage: "Code copied to the clipboard.",
      selected: "Selected",
      selectedMessage: "Code selected. Use your system shortcut to copy it.",
    }
  : {
      copied: "已复制",
      copiedMessage: "代码已复制到剪贴板。",
      selected: "已选中",
      selectedMessage: "代码已选中，请使用系统快捷键复制。",
    };

for (const button of document.querySelectorAll("[data-copy]")) {
  const defaultLabel = button.textContent;
  let resetLabel;
  button.addEventListener("click", async () => {
    const code = button.closest(".codebox").querySelector("code");
    clearTimeout(resetLabel);
    try {
      await navigator.clipboard.writeText(code.textContent);
      button.textContent = copyText.copied;
      copyMessage.textContent = copyText.copiedMessage;
    } catch {
      const range = document.createRange();
      range.selectNodeContents(code);
      const selection = window.getSelection();
      selection.removeAllRanges();
      selection.addRange(range);
      button.textContent = copyText.selected;
      copyMessage.textContent = copyText.selectedMessage;
    }
    resetLabel = setTimeout(() => {
      button.textContent = defaultLabel;
      copyMessage.textContent = "";
    }, 1800);
  });
}
