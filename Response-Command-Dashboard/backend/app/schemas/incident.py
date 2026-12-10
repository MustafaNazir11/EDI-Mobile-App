from pydantic import BaseModel, Field
from datetime import datetime
from typing import Optional
from ..models.incident import Priority, Status, IncidentType

class IncidentBase(BaseModel):
    incident_type: IncidentType
    description: str = Field(..., min_length=10, max_length=500)
    location_name: str = Field(..., min_length=3, max_length=200)
    latitude: float = Field(..., ge=-90, le=90)
    longitude: float = Field(..., ge=-180, le=180)
    affected_people: int = Field(default=1, ge=1, le=1000)
    reporter_name: Optional[str] = Field(None, max_length=100)
    reporter_phone: Optional[str] = Field(None, max_length=20)

class IncidentCreate(IncidentBase):
    priority: Priority = Field(default=Priority.MEDIUM)

class IncidentUpdate(BaseModel):
    priority: Optional[Priority] = None
    status: Optional[Status] = None
    description: Optional[str] = Field(None, min_length=10, max_length=500)

class IncidentResponse(BaseModel):
    id: int
    incident_type: IncidentType
    description: str
    location_name: str
    latitude: float
    longitude: float
    affected_people: int
    reporter_name: Optional[str]
    reporter_phone: Optional[str]
    priority: Priority
    status: Status
    created_at: datetime

    class Config:
        from_attributes = True
