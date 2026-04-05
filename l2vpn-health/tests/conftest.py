import pytest
from unittest.mock import patch


@pytest.fixture
def mock_run():
    """Mock subprocess.run for health collector tests."""
    with patch("app.health.subprocess.run") as mock:
        yield mock
