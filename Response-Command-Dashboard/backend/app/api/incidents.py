from fastapi import APIRouter, Depends, HTTPException
from sqlalchemy.orm import Session
from typing import List
from ..database import get_db
from ..models.incident import Incident as IncidentModel, Priority, Status
from ..schemas.incident import IncidentCreate, IncidentUpdate, IncidentResponse

router = APIRouter(prefix="/incidents", tags=["incidents"])

@router.get("/", response_model=List[IncidentResponse])
def read_incidents(
    skip: int = 0,
    limit: int = 100,
    priority: Priority = None,
    status: Status = None,
    db: Session = Depends(get_db)
):
    query = db.query(IncidentModel)
    
    if priority:
        query = query.filter(IncidentModel.priority == priority)
    if status:
        query = query.filter(IncidentModel.status == status)
    
    return query.offset(skip).limit(limit).all()

@router.get("/{incident_id}", response_model=IncidentResponse)
def read_incident(incident_id: int, db: Session = Depends(get_db)):
    incident = db.query(IncidentModel).filter(IncidentModel.id == incident_id).first()
    if incident is None:
        raise HTTPException(status_code=404, detail="Incident not found")
    return incident

@router.post("/", response_model=IncidentResponse, status_code=201)
def create_incident(incident: IncidentCreate, db: Session = Depends(get_db)):
    db_incident = IncidentModel(**incident.model_dump())
    db.add(db_incident)
    db.commit()
    db.refresh(db_incident)
    return db_incident

@router.put("/{incident_id}", response_model=IncidentResponse)
def update_incident(
    incident_id: int,
    incident: IncidentUpdate,
    db: Session = Depends(get_db)
):
    db_incident = db.query(IncidentModel).filter(IncidentModel.id == incident_id).first()
    if db_incident is None:
        raise HTTPException(status_code=404, detail="Incident not found")
    
    update_data = incident.model_dump(exclude_unset=True)
    for key, value in update_data.items():
        setattr(db_incident, key, value)
    
    db.commit()
    db.refresh(db_incident)
    return db_incident

@router.patch("/{incident_id}", response_model=IncidentResponse)
def patch_incident(
    incident_id: int,
    incident: IncidentUpdate,
    db: Session = Depends(get_db)
):
    return update_incident(incident_id, incident, db)
