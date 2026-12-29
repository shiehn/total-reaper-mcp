"""
Tool profiles for different use cases and LLM providers
"""

TOOL_PROFILES = {
    "groq-essential": {
        "name": "Groq Essential",
        "description": "Core REAPER functionality for providers with a 128-tool cap",
        "categories": [
            "Tracks",
            "Transport",
            "Media Items",
            "FX",
        ],
    },
    "groq-extended": {
        "name": "Groq Extended",
        "description": "Extended core functionality including MIDI, Project, Time Selection, and Markers",
        "categories": [
            "Tracks",
            "Transport",
            "Media Items",
            "FX",
            "MIDI",
            "Project",
            "Time Selection",
            "Markers",
        ],
    },
    "minimal": {
        "name": "Minimal",
        "description": "Bare minimum tools for testing",
        "categories": [
            "Tracks",
            "Transport",
            "Project",
        ],
    },
    "midi-production": {
        "name": "MIDI Production",
        "description": "Tools for MIDI-focused workflows",
        "categories": [
            "Agentic",
            "Tracks",
            "Transport",
            "MIDI",
            "MIDI Editor & Piano Roll",
            "Advanced MIDI Analysis & Generation",
            "Advanced MIDI Generation",
            "Time Selection",
            "Tempo & Time Signature",
        ],
    },
    "mixing": {
        "name": "Mixing",
        "description": "Tools for mixing and mastering",
        "categories": [
            "Agentic",
            "Tracks",
            "FX",
            "Track FX Extended",
            "Routing & Sends",
            "Bus Routing & Mixing Workflows",
            "Automation & Envelopes",
            "Rendering & Freezing",
        ],
    },
    "full": {
        "name": "Full",
        "description": "All available tools (deduplicated across categories)",
        "categories": None,
    },
    "dsl": {
        "name": "DSL/Macros",
        "description": "Natural language friendly DSL tools plus high-leverage agentic batch tools",
        "categories": [
            "Agentic",
            "DSL",
        ],
    },
    "dsl-production": {
        "name": "DSL Production",
        "description": "Agentic batch tools, DSL macros, advanced MIDI, FX, and rendering",
        "categories": [
            "Agentic",
            "DSL",
            "Advanced MIDI Generation",
            "FX",
            "Rendering & Freezing",
        ],
    },
}


def get_profile_categories(profile_name):
    """Get the list of categories for a given profile"""
    profile = TOOL_PROFILES.get(profile_name, TOOL_PROFILES["full"])
    return profile.get("categories", None)
