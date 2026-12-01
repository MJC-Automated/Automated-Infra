import unittest
from pathlib import Path

import yaml
from jinja2 import Environment


REPOSITORY_ROOT = Path(__file__).resolve().parents[2]
TEMPLATE = (
    REPOSITORY_ROOT
    / "ansible/bootstrap_playbooks/jenkins/roles/jenkins/templates/jenkins.yaml.j2"
)


class JenkinsJCasCThemeFormatTests(unittest.TestCase):
    def test_theme_manager_uses_light_and_dark_mapping(self):
        environment = Environment()
        environment.filters["bool"] = bool
        rendered = environment.from_string(TEMPLATE.read_text()).render(
            jenkins_system_message="test",
            jenkins_controller_executors=2,
            jenkins_admin_user="admin",
            jenkins_admin_password="secret",
            jenkins_agents=[],
            jenkins_url="https://jenkins.example.test",
            jenkins_disable_user_themes=True,
            jenkins_theme="darkSystem",
        )

        config = yaml.safe_load(rendered)
        self.assertEqual(
            config["appearance"]["themeManager"]["theme"],
            {"light": "noOp", "dark": "darkSystem"},
        )


if __name__ == "__main__":
    unittest.main()
