#!/usr/bin/env python3
"""Build and sign the "ShotPrompt" iPhone shortcut (see ios/README.md).

The shortcut: Take or Get Latest Screenshot -> Ask for Input (the prompt) ->
save the prompt before anything can fail (Copy to Clipboard, and append it
with the time to iCloud Drive/Shortcuts/ShotPrompt-drafts.txt) -> with
--vpn-id, connect the Tailscale VPN -> GET <receiver>/route, which names the
first Mac that answers -> Base64 Encode -> POST JSON {prompt, image} to that
Mac's /shot with the bearer token -> if the reply has an appLink, an "Open in
T3?" alert whose OK opens the new thread in the T3 iOS app
(t3code://threads/...); a 202 "pending" reply (the Mac has the shot, T3 is slow)
gets a "still starting" notification; otherwise a notification with the error. (A Shortcuts
notification cannot open anything when tapped.)

The receiver URL and token are Text actions with import questions, so the
iPhone asks for them when the file is imported; --url and --token only fill
the defaults. Without --token the file holds no secret.

  scripts/make-shortcut.py --output ios/ShotPrompt.shortcut
  scripts/make-shortcut.py --capture take --output ShotPrompt-BackTap.shortcut
  scripts/make-shortcut.py --capture return --output "ShotPrompt Return.shortcut"
  scripts/make-shortcut.py --url https://mac.tailnet.ts.net:8444 --token "$(defaults read io.github.aliir74.shot-prompt receiverToken)" --vpn-id <id> --output /tmp/mine.shortcut
"""
import argparse
import plistlib
import subprocess
import sys
import tempfile
import uuid
from pathlib import Path


def ref(action_uuid, name):
    return {"OutputName": name, "OutputUUID": action_uuid, "Type": "ActionOutput"}


def attachment(action_uuid, name):
    return {"Value": ref(action_uuid, name), "WFSerializationType": "WFTextTokenAttachment"}


def text(*pieces):
    """A text field: plain strings and (uuid, name) variable references, in order."""
    out, attachments = "", {}
    for piece in pieces:
        if isinstance(piece, str):
            out += piece
        elif isinstance(piece, dict):  # a raw variable, e.g. {"Type": "CurrentDate"}
            attachments[f"{{{len(out)}, 1}}"] = piece
            out += "￼"
        else:
            attachments[f"{{{len(out)}, 1}}"] = ref(*piece)
            out += "￼"
    return {"Value": {"string": out, "attachmentsByRange": attachments}, "WFSerializationType": "WFTextTokenString"}


def dictionary(items):
    return {
        "Value": {"WFDictionaryFieldValueItems": [
            {"WFItemType": 0, "WFKey": text(key), "WFValue": value} for key, value in items
        ]},
        "WFSerializationType": "WFDictionaryFieldValue",
    }


def action(identifier, **params):
    return {"WFWorkflowActionIdentifier": f"is.workflow.actions.{identifier}", "WFWorkflowActionParameters": params}


DRAFTS_FILE = "ShotPrompt-drafts.txt"


def vpn_connect(vpn_id):
    """Set VPN -> Connect for the Tailscale profile with this id (Settings -> VPN)."""
    return action("vpn.set", WFVPNOperation="Connect", WFVPN={
        "title": "Tailscale", "serverAddress": "Tailscale Mesh", "identifier": vpn_id,
        "appDescriptor": {"BundleIdentifier": "io.tailscale.ipn.ios", "Name": "Tailscale",
                          "TeamIdentifier": "W5364U7YZB"},
    })


def build(url, token, capture, vpn_id=None):
    ids = {k: str(uuid.uuid4()).upper()
           for k in ("url", "token", "shot", "prompt", "draft", "route", "target", "why", "b64", "post",
                     "message", "link", "pending", "routed", "group", "waiting")}
    shot_name = "Screenshot" if capture == "take" else "Latest Screenshots"
    auth = dictionary([("Authorization", text("Bearer ", (ids["token"], "Text")))])
    saved = "Your prompt is on the clipboard and in iCloud Drive/Shortcuts/" + DRAFTS_FILE + "."
    actions = [
        action("gettext", UUID=ids["url"], WFTextActionText=url),
        action("gettext", UUID=ids["token"], WFTextActionText=token),
        action("takescreenshot" if capture == "take" else "getlastscreenshot", UUID=ids["shot"]),
        action("ask", UUID=ids["prompt"], WFInputType="Text",
               WFAskActionPrompt="Ask T3 about this screenshot\nStart with @project to pick a project"),
        # Save the prompt first: a network step that fails stops the shortcut.
        action("setclipboard", WFInput=attachment(ids["prompt"], "Provided Input")),
        action("gettext", UUID=ids["draft"],
               WFTextActionText=text({"Type": "CurrentDate"}, "\n", (ids["prompt"], "Provided Input"), "\n")),
        # Append, not Prepend: Prepend writes nothing into a file that already exists, and a bare
        # variable writes no text at all; only a token string does (both tested on a Mac, 2026-12-09).
        action("file.append", WFFilePath=DRAFTS_FILE, WFAppendFileWriteMode="Append", WFAppendOnNewLine=True,
               WFInput=text((ids["draft"], "Text"))),
    ]
    if vpn_id:
        actions += [vpn_connect(vpn_id), action("delay", WFDelayTime=2)]
    actions += [
        # The first Mac that answers, in the receiver's receiverPeers order.
        action("downloadurl", UUID=ids["route"], ShowHeaders=True, WFURL=text((ids["url"], "Text"), "/route"),
               WFHTTPMethod="GET", WFHTTPHeaders=auth),
        action("getvalueforkey", UUID=ids["target"], WFInput=attachment(ids["route"], "Contents of URL"),
               WFGetDictionaryValueType="Value", WFDictionaryKey="url"),
        action("getvalueforkey", UUID=ids["why"], WFInput=attachment(ids["route"], "Contents of URL"),
               WFGetDictionaryValueType="Value", WFDictionaryKey="message"),
        action("conditional", GroupingIdentifier=ids["routed"], WFControlFlowMode=0, WFCondition=100,
               WFInput={"Type": "Variable", "Variable": attachment(ids["target"], "Dictionary Value")}),
        action("base64encode", UUID=ids["b64"], WFInput=attachment(ids["shot"], shot_name),
               WFEncodeMode="Encode", WFBase64LineBreakMode="None"),
        action("downloadurl", UUID=ids["post"], ShowHeaders=True,
               WFURL=text((ids["target"], "Dictionary Value"), "/shot"),
               WFHTTPMethod="POST", WFHTTPBodyType="JSON", WFHTTPHeaders=auth,
               WFJSONValues=dictionary([("prompt", text((ids["prompt"], "Provided Input"))),
                                        ("image", text((ids["b64"], "Base64 Encoded")))])),
        action("getvalueforkey", UUID=ids["message"], WFInput=attachment(ids["post"], "Contents of URL"),
               WFGetDictionaryValueType="Value", WFDictionaryKey="message"),
        action("getvalueforkey", UUID=ids["link"], WFInput=attachment(ids["post"], "Contents of URL"),
               WFGetDictionaryValueType="Value", WFDictionaryKey="appLink"),
        # If appLink has any value (condition 100): offer to open the thread.
        action("conditional", GroupingIdentifier=ids["group"], WFControlFlowMode=0, WFCondition=100,
               WFInput={"Type": "Variable", "Variable": attachment(ids["link"], "Dictionary Value")}),
        action("alert", WFAlertActionTitle="Open in T3?",
               WFAlertActionMessage=text((ids["message"], "Dictionary Value")),
               WFAlertActionCancelButtonShown=True),
        action("openurl", WFInput=text((ids["link"], "Dictionary Value"))),
        action("conditional", GroupingIdentifier=ids["group"], WFControlFlowMode=1),
        # A 202 with "pending": the Mac has the shot and T3 is slow. Not an error:
        # sending again would open a second thread.
        action("getvalueforkey", UUID=ids["pending"], WFInput=attachment(ids["post"], "Contents of URL"),
               WFGetDictionaryValueType="Value", WFDictionaryKey="pending"),
        action("conditional", GroupingIdentifier=ids["waiting"], WFControlFlowMode=0, WFCondition=100,
               WFInput={"Type": "Variable", "Variable": attachment(ids["pending"], "Dictionary Value")}),
        action("notification", WFNotificationActionTitle="T3: still starting",
               WFNotificationActionBody=text((ids["message"], "Dictionary Value"))),
        action("conditional", GroupingIdentifier=ids["waiting"], WFControlFlowMode=1),
        action("notification", WFNotificationActionTitle="T3",
               WFNotificationActionBody=text((ids["message"], "Dictionary Value"), " " + saved)),
        action("conditional", GroupingIdentifier=ids["waiting"], WFControlFlowMode=2),
        action("conditional", GroupingIdentifier=ids["group"], WFControlFlowMode=2),
        action("conditional", GroupingIdentifier=ids["routed"], WFControlFlowMode=1),
        action("notification", WFNotificationActionTitle="T3: no Mac answered",
               WFNotificationActionBody=text((ids["why"], "Dictionary Value"), " " + saved)),
        action("conditional", GroupingIdentifier=ids["routed"], WFControlFlowMode=2),
    ]
    question = lambda index, prompt, default: {
        "ActionIndex": index, "Category": "Parameter", "Parameter": "WFTextActionText",
        "Text": prompt, "DefaultValue": default,
    }
    return {
        "WFWorkflowActions": actions,
        "WFWorkflowClientVersion": "2607.0.2",
        "WFWorkflowMinimumClientVersion": 900,
        "WFWorkflowMinimumClientVersionString": "900",
        "WFWorkflowIcon": {"WFWorkflowIconStartColor": 255, "WFWorkflowIconGlyphNumber": 59511},
        "WFWorkflowImportQuestions": [
            question(0, "Receiver URL: https://<your Mac>.<tailnet>.ts.net:8444 (no trailing slash)", url),
            question(1, "Receiver token: defaults read io.github.aliir74.shot-prompt receiverToken", token),
        ],
        "WFWorkflowInputContentItemClasses": ["WFImageContentItem"],
        "WFWorkflowOutputContentItemClasses": [],
        "WFWorkflowTypes": [],
        "WFQuickActionSurfaces": [],
        "WFWorkflowHasShortcutInputVariables": False,
    }


def return_shortcut():
    # Open App accepts the bundle identifier as text. Nothing keeps Shortcuts
    # from asking to share the opened app as output with the calling app.
    return {
        "WFWorkflowActions": [
            action("openapp", WFSelectedApp={"Value": {"Type": "ExtensionInput"},
                                             "WFSerializationType": "WFTextTokenAttachment"}),
            action("nothing"),
        ],
        "WFWorkflowClientVersion": "2607.0.2",
        "WFWorkflowMinimumClientVersion": 900,
        "WFWorkflowHasShortcutInputVariables": True,
        "WFWorkflowInputContentItemClasses": ["WFStringContentItem"],
        "WFWorkflowOutputContentItemClasses": [],
        "WFWorkflowTypes": [],
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--url", default="https://your-mac.your-tailnet.ts.net:8444")
    parser.add_argument("--token", default="")
    parser.add_argument("--capture", choices=["latest", "take", "return"], default="latest",
                        help="latest: screenshot automation, take: Back Tap, return: native app return helper")
    parser.add_argument("--vpn-id", help="connect this Tailscale VPN profile first: the identifier of an existing "
                        "Set VPN action for Tailscale on the phone (each device has its own)")
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--unsigned", action="store_true", help="write the plist without signing")
    args = parser.parse_args()
    workflow = return_shortcut() if args.capture == "return" else build(
        args.url.rstrip("/"), args.token, args.capture, args.vpn_id)
    data = plistlib.dumps(workflow, fmt=plistlib.FMT_BINARY)
    if args.unsigned:
        args.output.write_bytes(data)
        return
    with tempfile.TemporaryDirectory() as tmp:
        raw = Path(tmp) / "ShotPrompt.shortcut"
        raw.write_bytes(data)
        result = subprocess.run(["shortcuts", "sign", "--mode", "anyone", "--input", raw, "--output", args.output],
                                capture_output=True, text=True)
        if result.returncode != 0 or not args.output.exists():
            sys.exit(f"shortcuts sign failed: {result.stderr.strip() or result.stdout.strip()}")


if __name__ == "__main__":
    main()
