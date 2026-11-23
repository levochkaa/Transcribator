#!/usr/bin/env python3
"""Builds and signs the iPhone shortcut: Record Audio -> POST to the server -> clipboard and a notification.

    TRANSCRIBATOR_TOKEN=... ./scripts/make-shortcut.py https://host/transcribe out/Транскрибатор.shortcut

The token ends up inside the shortcut, so keep the output file private.
"""
import os
import plistlib
import subprocess
import sys
import tempfile
import uuid


def output(action_uuid, name):
    return {"OutputName": name, "OutputUUID": action_uuid, "Type": "ActionOutput"}


def variable(action_uuid, name):
    return {"Value": output(action_uuid, name), "WFSerializationType": "WFTextTokenAttachment"}


def text(string="", attachment=None):
    value = {"string": string, "attachmentsByRange": {}}
    if attachment:
        value = {"string": "￼" + string, "attachmentsByRange": {"{0, 1}": attachment}}
    return {"Value": value, "WFSerializationType": "WFTextTokenString"}


def action(identifier, **parameters):
    return {"WFWorkflowActionIdentifier": identifier, "WFWorkflowActionParameters": parameters}


def build(url, token):
    record, request, result = (str(uuid.uuid4()).upper() for _ in range(3))
    actions = [
        action(
            "is.workflow.actions.recordaudio",
            UUID=record,
            WFRecordingCompression="Normal",
            WFRecordingStart="Immediately",
            WFRecordingEnd="On Tap",
        ),
        action(
            "is.workflow.actions.downloadurl",
            UUID=request,
            WFURL=url,
            WFHTTPMethod="POST",
            ShowHeaders=True,
            WFHTTPHeaders={
                "Value": {
                    "WFDictionaryFieldValueItems": [
                        {"WFItemType": 0, "WFKey": text("Authorization"), "WFValue": text(f"Bearer {token}")}
                    ]
                },
                "WFSerializationType": "WFDictionaryFieldValue",
            },
            WFHTTPBodyType="File",
            WFRequestVariable=variable(record, "Recorded Audio"),
        ),
        # Coerce the response to plain text before it goes to the clipboard.
        action("is.workflow.actions.gettext", UUID=result, WFTextActionText=text(attachment=output(request, "Contents of URL"))),
        action("is.workflow.actions.setclipboard", WFInput=variable(result, "Text")),
        action(
            "is.workflow.actions.notification",
            WFNotificationActionTitle=text("Скопировано"),
            WFNotificationActionBody=text(attachment=output(result, "Text")),
            WFNotificationActionSound=False,
        ),
    ]
    return {
        "WFWorkflowActions": actions,
        "WFWorkflowClientVersion": "3600.0.1",
        "WFWorkflowMinimumClientVersion": 900,
        "WFWorkflowMinimumClientVersionString": "900",
        "WFWorkflowIcon": {"WFWorkflowIconStartColor": 4271458815, "WFWorkflowIconGlyphNumber": 59511},
        "WFWorkflowImportQuestions": [],
        "WFWorkflowInputContentItemClasses": [],
        "WFWorkflowOutputContentItemClasses": [],
        "WFWorkflowTypes": [],
        "WFQuickActionSurfaces": [],
        "WFWorkflowHasShortcutInputVariables": False,
        "WFWorkflowHasOutputFallback": False,
    }


def main():
    if len(sys.argv) != 3 or not os.environ.get("TRANSCRIBATOR_TOKEN"):
        sys.exit(__doc__)
    url, out = sys.argv[1:]
    with tempfile.TemporaryDirectory() as tmp:
        unsigned = os.path.join(tmp, "unsigned.shortcut")
        with open(unsigned, "wb") as f:
            plistlib.dump(build(url, os.environ["TRANSCRIBATOR_TOKEN"].strip()), f, fmt=plistlib.FMT_BINARY)
        # iOS imports only signed shortcut files.
        subprocess.run(["shortcuts", "sign", "--mode", "anyone", "--input", unsigned, "--output", out], check=True)


if __name__ == "__main__":
    main()
