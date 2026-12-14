"""Adds 3 sample camps and one central depot to every district. Safe to run again: existing ones are kept.
Usage (from backend/):  python create_sample_camps.py"""
import os

os.environ.setdefault("FIREBASE_KEY_PATH", "serviceAccountKey.json")
from main import create_samples  # noqa: E402

print("Added:", create_samples())
