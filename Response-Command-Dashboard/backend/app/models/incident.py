from sqlalchemy import Column, Integer, String, Float, DateTime, Enum as SQLEnum
from datetime import datetime
from ..database import Base
import enum

class Priority(str, enum.Enum):
    CRITICAL = "critical"
    HIGH = "high"
    MEDIUM = "medium"
    LOW = "low"

class Status(str, enum.Enum):
    ACTIVE = "active"
    UNDER_REVIEW = "under_review"
    RESOLVED = "resolved"
    CLOSED = "closed"

class IncidentType(str, enum.Enum):
    FIRE = "fire"
    MEDICAL = "medical"
    TRAFFIC = "traffic"
    FLOOD = "flood"
    EARTHQUAKE = "earthquake"
    ACCIDENT = "accident"
    OTHER = "other"

class Incident(Base):
    __tablename__ = "incidents"

    id = Column(Integer, primary_key=True, index=True)
    incident_type = Column(SQLEnum(IncidentType), nullable=False)
    description = Column(String, nullable=False)
    location_name = Column(String, nullable=False)
    latitude = Column(Float, nullable=False)
    longitude = Column(Float, nullable=False)
    affected_people = Column(Integer, default=1)
    reporter_name = Column(String, nullable=True)
    reporter_phone = Column(String, nullable=True)
    priority = Column(SQLEnum(Priority), nullable=False, default=Priority.MEDIUM)
    status = Column(SQLEnum(Status), nullable=False, default=Status.ACTIVE)
    created_at = Column(DateTime, default=datetime.utcnow)
