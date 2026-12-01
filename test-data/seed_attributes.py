"""
Adds the test attributes from attributes.csv to the imported students of a course.

Run it in the web container, after "Import students" in Teamable:

    docker compose exec web python /test-data/seed_attributes.py [--course NAME | --course-id ID]

It can be repeated: existing attributes are reused, and the listed students get the
values of the file again. Students are matched by first and last name, because the
Moodle import delivers no student ID.
"""

import argparse
import csv
import os
import sys
from pathlib import Path

sys.path.insert(0, os.getcwd())  # /code in the container
os.environ.setdefault("DJANGO_SETTINGS_MODULE", "teamable.settings")

import django  # noqa: E402

django.setup()

from django.db import transaction  # noqa: E402

from app.models.attribute import (  # noqa: E402
    Attribute,
    AttributeManageType,
    AttributeOption,
    AttributeResponse,
    AttributeValueType,
)
from app.models.course import Course  # noqa: E402
from app.models.course_member import UserRole  # noqa: E402

CSV_FILE = Path(__file__).with_name("attributes.csv")

# column in attributes.csv -> attribute in Teamable, options as {value: label}
ATTRIBUTES = {
    "programming_experience": {
        "name": "Programming experience",
        "question": "How much programming experience do you have?",
        "value_type": AttributeValueType.NUMBER,
        "options": {"1": "Beginner", "2": "Intermediate", "3": "Advanced"},
    },
    "study_program": {
        "name": "Study program",
        "question": "Which program do you study?",
        "value_type": AttributeValueType.STRING,
        "options": {"MSI": "MSI", "BIT": "BIT", "WIN": "WIN"},
    },
}


def find_course(args) -> Course:
    if args.course_id is not None:
        courses = Course.objects.filter(pk=args.course_id)
    else:
        courses = Course.objects.filter(name=args.course)
    if len(courses) == 1:
        return courses[0]
    existing = ", ".join(f"{c.pk}: {c.name}" for c in Course.objects.order_by("id"))
    reason = "more than one course matches" if courses else "course not found"
    sys.exit(
        f"Error: {reason}. Pass --course-id. Courses in Teamable: {existing or 'none'}"
    )


def get_options(course: Course, definition: dict) -> dict:
    attribute, _ = Attribute.objects.get_or_create(
        course=course,
        name=definition["name"],
        manage_type=AttributeManageType.USER_MANAGED,
        defaults={
            "question": definition["question"],
            "value_type": definition["value_type"],
            "max_selections": 1,
        },
    )
    return {
        value: AttributeOption.objects.get_or_create(
            attribute=attribute, value=value, defaults={"label": label}
        )[0]
        for value, label in definition["options"].items()
    }


@transaction.atomic
def seed(course: Course) -> tuple:
    options = {column: get_options(course, d) for column, d in ATTRIBUTES.items()}
    students = course.course_members.filter(role=UserRole.STUDENT)
    seeded, missing = [], []

    with CSV_FILE.open(encoding="utf-8", newline="") as file:
        for row in csv.DictReader(file):
            name = f"{row['firstname']} {row['lastname']}"
            members = students.filter(
                first_name=row["firstname"], last_name=row["lastname"]
            )
            if not members:
                missing.append(name)
            for member in members:
                for column, by_value in options.items():
                    option = by_value[row[column]]
                    AttributeResponse.objects.filter(
                        course_member=member,
                        attribute_option__attribute=option.attribute,
                    ).delete()
                    AttributeResponse.objects.create(
                        course_member=member, attribute_option=option
                    )
                seeded.append(member.pk)
    return seeded, missing, students.exclude(pk__in=seeded)


def main():
    parser = argparse.ArgumentParser(description="Add the test attributes to a course")
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--course", default="Kurs1", help="name in Teamable")
    group.add_argument("--course-id", type=int, help="ID in Teamable")
    course = find_course(parser.parse_args())

    seeded, missing, others = seed(course)
    print(f"Course {course}: attributes set for {len(seeded)} students")
    if missing:
        print(f"Not imported yet: {', '.join(missing)}")
    if others:
        print(f"Not in {CSV_FILE.name}: {', '.join(s.name for s in others)}")
    if not seeded:
        sys.exit("Error: no student found. Import the students in Teamable first.")


if __name__ == "__main__":
    main()
