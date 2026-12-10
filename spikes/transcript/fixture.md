# A reply worth scrolling

The draft should stay visible while you read older output. A terminal resize can rewrap this whole paragraph without changing what the reply says.

## Copy this example

```python
def greet(name):
    return f"Hello, {name}!"
```

## Compare the options

| Owner | What it keeps | What it can change |
| --- | --- | --- |
| Terminal | Native scrollback | Not the bytes already printed |
| Application | A scrollable view | Wrapping, style, refresh |

## More examples

- **Example 01:** The draft stays put.
- **Example 02:** The reply keeps arriving.
- **Example 03:** The viewport can move independently.
- **Example 04:** The earlier code block remains available.
- **Example 05:** A reading position is different from a cursor position.
- **Example 06:** A pasted draft may span several lines.

```python
progress = "still open"
progress = "fence completed"
```

- **Example 07:** Narrow windows wrap ordinary prose.
- **Example 08:** Wide windows can show the whole table.
- **Example 09:** The reader may return to the bottom.
- **Example 10:** The terminal still belongs to the app until exit.
- **Example 11:** New output should not pull a reader away from history.
- **Example 12:** Two adjacent paragraphs are separate Markdown blocks.
- **Example 13:** A wrapped row is not a semantic anchor.
- **Example 14:** Libraries can own more than the editing keys.
- **Example 15:** Terminal selection and application selection differ.
- **Example 16:** The same draft can be submitted after resizing.
- **Example 17:** Recent output continues until the end marker arrives.
- **Example 18:** Copy should not mutate the draft.
- **Example 19:** A reply can exceed the height of any test terminal.
- **Example 20:** End of streamed reply.
