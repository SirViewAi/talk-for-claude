import JarvisCore

/// What the model can do. The list has to stay the same for a whole conversation.
enum Tools {
    static let all: [JSON] = [
        // Screenshots, zoom, mouse and keyboard, defined by Anthropic and carried out by `Hands`.
        ["type": "computer_toolset_20260801"],
        tool(
            "open_app",
            "Open a Mac app, or bring it to the front if it is already running. Use the name the user says, in Turkish or English. The result says which display its window is on; that display becomes the active one.",
            ["name": ["type": "string", "description": "App name, e.g. Safari, Notlar, Spotify"]], required: ["name"]),
        tool(
            "quit_app",
            "Quit a running app the way its own Quit command does. It is never forced, so an app with unsaved work may ask about saving instead of closing; the result says so.",
            ["name": ["type": "string"]], required: ["name"]),
        tool(
            "open_url", "Open a web page in the user's default browser.",
            ["url": ["type": "string", "description": "Full address starting with https://"]], required: ["url"]),
        tool("list_windows", "List the displays, the windows on each of them from front to back with their position, and the other running apps.", [:], required: []),
        tool(
            "switch_display", "Make another display the active one and get a screenshot of it. Screenshots, coordinates and marks always belong to the active display.",
            ["display": ["type": "integer", "description": "Display number, as listed in the situation"]], required: ["display"]),
        tool(
            "place_window", "Move an app's front window to a display and size it to all or part of that display. The display becomes the active one.",
            [
                "app": ["type": "string"], "display": ["type": "integer"],
                "area": ["type": "string", "enum": ["full", "left", "right", "top", "bottom", "center"], "description": "full fills the display without entering full-screen mode; center keeps the window's size"],
            ], required: ["app", "display", "area"]),
        tool(
            "move_cursor_by", "Nudge the pointer from where it is now by physical pixels, finer than screenshot coordinates on a Retina display. Follow it with a click without a coordinate to click exactly there.",
            ["dx": ["type": "integer", "description": "Positive is right"], "dy": ["type": "integer", "description": "Positive is down"]], required: ["dx", "dy"]),
        markScreen,
        tool(
            "watch_screen", "Start or stop keeping an eye on the user's screen between their requests, so you can speak up when something matters. Use it when they ask you to watch, follow along or look out for something.",
            ["on": ["type": "boolean"], "focus": ["type": "string", "description": "What to look out for, in a few words, if they said"]], required: ["on"]),
        tool(
            "remind", "Say something to the user later, at a moment they choose. This is the only way to do anything later; you can't wait by yourself.",
            [
                "action": ["type": "string", "enum": ["add", "list", "cancel"]],
                "text": ["type": "string", "description": "For add: what you will say then, worded as you would say it to them"],
                "in_seconds": ["type": "integer", "description": "For add: how long from now"],
                "at": ["type": "string", "description": "For add, instead of in_seconds: the next time the clock shows this, as HH:MM in 24 hours"],
                "id": ["type": "integer", "description": "For cancel: which one. Leave it out to cancel all"],
            ], required: ["action"]),
        tool(
            "adjust_yourself", "Change how you work when they ask for it: speak slower or faster, stop listening until they switch the microphone back on, or quit. The last two happen once you have finished speaking.",
            ["what": ["type": "string", "enum": ["speak_slower", "speak_faster", "stop_listening", "quit"]]], required: ["what"]),
    ]

    static let markScreen = tool(
        "mark_screen",
        "Draw on the user's screen, over all windows, to show them where to look. The marks can't be clicked and don't get in the way. New marks replace the old ones; an empty list clears them.",
        [
            "marks": [
                "type": "array",
                "items": [
                    "type": "object",
                    "properties": [
                        "shape": [
                            "type": "string", "enum": ["circle", "box", "arrow", "spotlight"],
                            "description": "circle for a button or icon, box for an area or a line of text, arrow for something tiny, spotlight to darken everything else",
                        ],
                        "region": ["type": "array", "items": ["type": "number"], "description": "[x0, y0, x1, y1] around the thing itself, in screenshot pixels of the active display"],
                        "label": ["type": "string", "description": "At most a few words, in the user's language"],
                    ],
                    "required": ["shape", "region"],
                ],
            ]
        ], required: ["marks"])

    // `eager_input_streaming` stays off on purpose. It speeds up inputs that are pages long, at the price
    // of the API no longer checking them. These are a few words each, and they move a real mouse.
    private static func tool(_ name: String, _ description: String, _ properties: JSON, required: [String]) -> JSON {
        [
            "name": .string(name), "description": .string(description),
            "input_schema": ["type": "object", "properties": properties, "required": .array(required.map(JSON.string))],
        ]
    }
}
