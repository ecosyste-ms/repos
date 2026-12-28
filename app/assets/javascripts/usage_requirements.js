document.addEventListener("DOMContentLoaded", () => {
  const input = document.querySelector("input[data-requirements-url]")
  if (!input) return

  const select = document.createElement("select")
  select.id = "requirement-options"
  select.className = "form-select"
  input.labels[0].htmlFor = select.id
  input.setAttribute("aria-label", "Exact requirement")
  input.classList.add("mt-2")
  input.placeholder = "Enter an exact requirement"
  input.before(select)

  const other = new Option("Other…", "")
  select.addEventListener("change", () => {
    const custom = select.selectedOptions[0] === other
    input.hidden = !custom
    input.value = select.value
    if (custom) input.focus()
  })

  const { kind, file_kind } = input.form.elements
  let request
  async function load() {
    request?.abort()
    request = new AbortController()
    const url = new URL(input.dataset.requirementsUrl, location.origin)
    if (kind.value) url.searchParams.set("kind", kind.value)
    if (file_kind.value) url.searchParams.set("file_kind", file_kind.value)

    select.replaceChildren(new Option("Any requirement", ""))
    if (input.value) select.add(new Option(input.value, input.value))
    select.add(other)
    select.value = input.value
    input.hidden = true
    try {
      const response = await fetch(url, { signal: request.signal })
      if (!response.ok) return
      const rows = await response.json()
      for (const row of rows) {
        const label = `${row.requirement} (${row.dependents_count.toLocaleString()} total)`
        if (row.requirement === select.value) select.selectedOptions[0].text = label
        else select.add(new Option(label, row.requirement), other)
      }
    } catch {
      // The exact requirement field still works without suggestions.
    }
  }

  kind.addEventListener("change", load)
  file_kind.addEventListener("change", load)
  load()
})
