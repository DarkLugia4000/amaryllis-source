"""Deterministic aggregate lift and longitudinal plant for offline control scenarios."""
from dataclasses import dataclass
from functools import lru_cache
import bisect
import csv
import hashlib
import math
from pathlib import Path
import statistics


@lru_cache(maxsize=8)
def pressure_points(min_y=-64, logical_height=384, sea_level=63):
    """Construct the inspected Sable 2.0.5 default pressure interpolation knots."""
    end=min_y+logical_height; taper=end-40
    at=max(min_y,math.log(1.5)/-.004+sea_level); points=[]
    while True:
        value=math.exp(-.004*(at-sea_level));points.append((at,value,-.004*value))
        if at<sea_level and at+200>=sea_level: at=sea_level
        elif at<taper and at+200>=taper: at=taper
        elif at>=taper: break
        else: at+=200
    points.append((end,0,-2*points[-1][1]/40))
    return points


def pressure(y,min_y=-64,logical_height=384,sea_level=63):
    """Evaluate Sable's cubic pressure segments, including the upper 40-block taper."""
    points=pressure_points(min_y,logical_height,sea_level)
    i=bisect.bisect_right([p[0] for p in points],y)-1
    if i<0:return points[0][1]
    if i>=len(points)-1:return points[-1][1]
    x,a,m=points[i];nx,b,n=points[i+1];dx=nx-x;dy=b-a;t=(y-x)/dx
    return max(0,(((m+n)*dx-2*dy)*t+3*dy-(2*m+n)*dx)*t*t+dx*m*t+a)


@dataclass
class Plant:
    """Advance aggregate raw lift, altitude and speed under bounded applied commands."""
    mass: float=147739.375
    gravity: float=11.0
    altitude: float=250.0
    vertical_speed: float=0.0
    speed: float=0.0
    raw_lift: float=0.0
    maximum_raw_lift: float=1200000.0
    gas_lag: float=2.0
    gas_delay: float=0.0
    vertical_drag: float=.019
    drag_tau: float=5.5
    drive_acceleration: float=5.0
    pressure_offset: float=0.0
    constant_pressure: float=None
    time: float=0.0

    def __post_init__(self):
        self.history=[]
        self.acceleration=0.0
        if self.raw_lift==0:self.raw_lift=self.mass/max(self.air_pressure(),1e-9)

    def air_pressure(self):
        """Return the profile pressure at the modeled envelope sampling height."""
        return self.constant_pressure if self.constant_pressure is not None else pressure(self.altitude+self.pressure_offset)

    def step(self,raw_target,drive,dt):
        """Integrate delayed first-order fill and drag with at most 0.05-second substeps."""
        if not math.isfinite(dt) or dt<=0:raise ValueError('positive finite timestep required')
        raw_target=max(0,min(self.maximum_raw_lift,raw_target));drive=max(-1,min(1,drive))
        self.history.append((self.time,raw_target))
        n=max(1,math.ceil(dt/.05));h=dt/n
        for _ in range(n):
            eligible=self.time-self.gas_delay
            while len(self.history)>1 and self.history[1][0]<=eligible:self.history.pop(0)
            goal=self.history[0][1] if self.history[0][0]<=eligible else self.raw_lift
            self.raw_lift=goal+(self.raw_lift-goal)*math.exp(-h/max(self.gas_lag,1e-6))
            support=self.raw_lift*self.air_pressure()/self.mass
            k=self.gravity*self.vertical_drag
            forcing=self.gravity*(support-1)
            old=self.vertical_speed
            if k>0:
                equilibrium=forcing/k;decay=math.exp(-k*h)
                self.vertical_speed=equilibrium+(old-equilibrium)*decay
                self.altitude+=equilibrium*h+(old-equilibrium)*(1-decay)/k
            else:
                self.vertical_speed=old+forcing*h;self.altitude+=old*h+forcing*h*h/2
            self.acceleration=(self.vertical_speed-old)/h
            equilibrium=self.drive_acceleration*drive*(self.air_pressure()/.55)*self.drag_tau
            self.speed=equilibrium+(self.speed-equilibrium)*math.exp(-h/self.drag_tau)
            self.time+=h
        return self


def calibrate(recording):
    """Fit applied-volume response and record the active pressure basis for every window."""
    path=Path(recording);rows=list(csv.DictReader(path.open(encoding='utf-8-sig',newline='')))
    def number(row,key):
        try:
            x=float(row[key]);return x if math.isfinite(x) else None
        except (KeyError,ValueError,TypeError):return None
    windows=[];current=None
    for index,row in enumerate(rows):
        source=row.get('air_pressure_source') or 'UNKNOWN'
        if current is None or current['pressureSource']!=source:
            current={'pressureSource':source,'firstRow':index,'lastRow':index};windows.append(current)
        current['lastRow']=index
    observations=[]
    for row in rows:
        keys=['epoch_ms']+[q+'_'+k for k in ['filled_volume','applied_target_total','lift'] for q in ['fl','fr','bl','br']]
        values={k:number(row,k) for k in keys}
        if all(v is not None for v in values.values()):
            observations.append((values['epoch_ms']/1000,sum(values[q+'_filled_volume'] for q in ['fl','fr','bl','br']),
                sum(values[q+'_applied_target_total'] for q in ['fl','fr','bl','br']),sum(values[q+'_lift'] for q in ['fl','fr','bl','br'])))
    fit=None
    # Fit physical response to applied targets; command transmission delay is excluded.
    if len(observations)>20 and len(windows)==1 and windows[0]['pressureSource']!='UNKNOWN':
        best=None;times=[x[0] for x in observations]
        for delay in [0,.25,.5,1,2,3]:
            for tau in [.1,.25,.5,1,2,3,5,8,12,20]:
                predicted=observations[0][1];errors=[]
                for i in range(1,len(observations)):
                    dt=times[i]-times[i-1]
                    j=max(0,bisect.bisect_right(times,times[i-1]-delay)-1)
                    goal=observations[j][2]
                    predicted=goal+(predicted-goal)*math.exp(-dt/tau)
                    errors.append((predicted-observations[i][1])**2)
                rmse=math.sqrt(statistics.mean(errors))
                if best is None or rmse<best[0]:best=(rmse,delay,tau)
        fit={'rmseVolume':best[0],'delaySeconds':best[1],'lagSeconds':best[2],
             'method':'grid-search full-window first-order applied-target response',
             'rawLiftPerVolume':statistics.median(x[3]/x[1] for x in observations if x[1]>0),
             'status':'estimated; aggregate approximation; grid and sampling resolution limit precision'}
    for window in windows:
        selected=rows[window['firstRow']:window['lastRow']+1]
        window['startEpochMs']=selected[0].get('epoch_ms');window['endEpochMs']=selected[-1].get('epoch_ms')
        for key in ['air_pressure','air_pressure_sensor','air_pressure_sable','altitude']:
            values=[v for row in selected if (v:=number(row,key)) is not None]
            window[key]={'samples':len(values),'min':min(values) if values else None,'max':max(values) if values else None}
        window['samplingLocation']='Sable pressure: reported vessel CoM; sensor height offset unverified'
    return {'schemaVersion':1,'recording':path.as_posix(),'sha256':hashlib.sha256(path.read_bytes()).hexdigest(),
        'rows':len(rows),'windows':windows,'gasResponseFit':fit,
        'parameters':{'dragTauSeconds':{'value':5.5,'status':'prior measured estimate; exact fit window unestablished'},
         'verticalDragWeightPerBps':{'value':.019,'status':'prior measured estimate; exact fit window unestablished'},
         'pressureCurve':{'value':'Sable 2.0.5 default; minY -64, logicalHeight 384, seaLevel 63',
          'status':'inspected default; active-world override unverified'}},
        'limitations':['No rotational or lateral dynamics','Provider allocation and endpoint ramps are outside this aggregate plant',
         'Source transitions require separate fits','Fits do not establish physical-flight acceptance']}


@dataclass
class PlanarPlant:
    """Horizontal Amaryllis motion for route-guidance scenarios.

    Yaw follows a first-order response to yaw demand after a transport delay.
    At rest (below 1 b/s): 2 s delay, 6 s time constant, 1.05 deg/s per unit
    demand (fit to the 2026-11-28 ALIGN recording, RMS error 0.028 deg/s over a
    100 s turn). Moving (2 b/s and above): 2.5 s delay, 4 s time constant,
    0.88 deg/s per unit demand (fit to the 2026-12-01 turn-rate recording,
    45-50 degree turns at 2, 6.4 and 20.5 b/s, RMS error 0.052 deg/s; the at-rest
    values give 0.115 there). The two blend linearly between 1 and 2 b/s.
    Forward motion uses the propulsion chain measured from main-bearing readings
    (source/core/avionics/propulsion_model.lua): thrust lags 1.22e6 x output by
    1.5 s rising and 2.5 s falling; hull acceleration is 5.04e-6 x thrust - v/4.8 s.
    Output follows core's selected-speed loop limits: rising 0.25/s, released at
    0.08/s by the endpoints. A zero target reverses after the output reaches zero
    and a 1 s gearshift, braking at 0.06 per b/s above the 2 b/s stop band (as
    core's defaults); there is no reverse for a nonzero target, as core has no
    reverse_brake_margin_bps configured. Sideways thrust acts after `side_delay`
    seconds and moves the vessel at up to 1.4 b/s, matching recorded manual
    strafe. An optional steady
    sideways disturbance (`drift`, b/s) models asymmetric thrust.
    These are aggregate approximations for guidance tests, not physical models.
    """
    x: float=0.0
    z: float=0.0
    heading: float=90.0
    speed: float=0.0
    yaw_rate: float=0.0
    side_speed: float=0.0
    yaw_gain: float=1.05
    yaw_delay: float=2.0
    yaw_tau: float=6.0
    yaw_gain_moving: float=.88
    yaw_delay_moving: float=2.5
    yaw_tau_moving: float=4.0
    output: float=None
    thrust: float=None
    thrust_per_output: float=1.22e6
    thrust_rise: float=1.5
    thrust_decay: float=2.5
    accel_per_thrust: float=5.04e-6
    drag_tau: float=4.8
    output_rise: float=0.25
    output_release: float=0.08
    gearshift: float=1.0
    brake_gain: float=0.06
    stop_band: float=2.0
    side_delay: float=6.0
    side_maximum: float=1.4
    side_tau: float=0.7
    drift: float=0.0
    time: float=0.0

    def __post_init__(self):
        self.yaw_history=[];self.side_history=[]
        if self.output is None:self.output=self.speed/(self.accel_per_thrust*self.thrust_per_output*self.drag_tau)
        if self.thrust is None:self.thrust=self.thrust_per_output*self.output
        self.shifting=0.0

    def _forward(self,target,h):
        steady=1/(self.accel_per_thrust*self.thrust_per_output*self.drag_tau)
        if target<=0.01:
            goal=-min(1.0,self.brake_gain*max(0.0,self.speed-self.stop_band))
        else:
            goal=max(0.0,target*steady+0.05*(target-self.speed))
        u=self.output
        if (goal<0 and u>=0) or (goal>0 and u<0):
            if u>0:self.output=max(0.0,u-self.output_release*h)
            elif u<0:self.output=min(0.0,u+self.output_release*h)
            elif goal!=0:
                self.shifting+=h
                if self.shifting>=self.gearshift:self.output=math.copysign(1e-6,goal);self.shifting=0.0
        else:
            rate=self.output_rise if abs(goal)>abs(u) else self.output_release
            self.output=u+max(-rate*h,min(rate*h,goal-u))
        goal_thrust=self.thrust_per_output*self.output
        falling=abs(goal_thrust)<abs(self.thrust) or goal_thrust*self.thrust<0
        tau=self.thrust_decay if falling else self.thrust_rise
        self.thrust=goal_thrust+(self.thrust-goal_thrust)*math.exp(-h/tau)
        self.speed+=(self.accel_per_thrust*self.thrust-self.speed/self.drag_tau)*h

    def _delayed(self,history,delay):
        eligible=self.time-delay
        while len(history)>1 and history[1][0]<=eligible:history.pop(0)
        return history[0][1] if history and history[0][0]<=eligible else 0.0

    def step(self,yaw_demand,speed_target,side_demand,dt):
        """Advance by dt seconds with 0.05-second substeps; demands are held for the step."""
        if not math.isfinite(dt) or dt<=0:raise ValueError('positive finite timestep required')
        self.yaw_history.append((self.time,max(-1,min(1,yaw_demand))))
        self.side_history.append((self.time,max(-1,min(1,side_demand))))
        n=max(1,math.ceil(dt/.05));h=dt/n
        for _ in range(n):
            # Blend the at-rest and moving yaw fits over 1-2 b/s of forward speed.
            m=max(0.0,min(1.0,abs(self.speed)-1.0))
            gain=self.yaw_gain+(self.yaw_gain_moving-self.yaw_gain)*m
            delay=self.yaw_delay+(self.yaw_delay_moving-self.yaw_delay)*m
            tau=self.yaw_tau+(self.yaw_tau_moving-self.yaw_tau)*m
            u=self._delayed(self.yaw_history,delay)
            goal=gain*u
            self.yaw_rate=goal+(self.yaw_rate-goal)*math.exp(-h/tau)
            self.heading=(self.heading+self.yaw_rate*h)%360
            self._forward(speed_target,h)
            s=self._delayed(self.side_history,self.side_delay)
            magnitude=max(0.0,(abs(s)-.2)/.6);goal=self.side_maximum*min(1.0,magnitude)*(1 if s>0 else -1)
            self.side_speed=goal+(self.side_speed-goal)*math.exp(-h/self.side_tau)
            r=math.radians(self.heading)
            fx,fz=math.sin(r),-math.cos(r);rx,rz=math.cos(r),math.sin(r)
            sideways=self.side_speed+self.drift
            self.x+=(fx*self.speed+rx*sideways)*h;self.z+=(fz*self.speed+rz*sideways)*h
            self.time+=h
        return self

    def velocity(self):
        r=math.radians(self.heading)
        sideways=self.side_speed+self.drift
        return (math.sin(r)*self.speed+math.cos(r)*sideways,-math.cos(r)*self.speed+math.sin(r)*sideways)


@dataclass
class HeadingLoop:
    """Core's selected-heading cascade (thrust.lua) with shipped heading_control settings.

    Commanded yaw rate is 0.5 deg/s per degree of error (4 s of measured rate is
    subtracted during AP acquisition), the rate PID uses twice kp, and the output
    is slew-limited at 0.25 per second.
    """
    rate_per_degree: float=0.5
    maximum_rate: float=10.0
    rate_filter: float=0.5
    kp: float=0.05
    ki: float=0.005
    integral_limit: float=20.0
    slew: float=0.25
    measured: float=None
    last_heading: float=None
    integral: float=0.0
    output: float=0.0

    def step(self,target,heading,dt,acquisition=False):
        if self.last_heading is None:
            self.last_heading=heading;return self.output
        raw=((heading-self.last_heading+180)%360-180)/dt;self.last_heading=heading
        alpha=dt/(self.rate_filter+dt)
        self.measured=raw if self.measured is None else self.measured+alpha*(raw-self.measured)
        error=(target-heading+180)%360-180
        steering=error-self.measured*4 if acquisition else error
        rate=max(-self.maximum_rate,min(self.maximum_rate,steering*self.rate_per_degree))
        rate_error=rate-self.measured
        if acquisition and self.integral*rate_error<0:self.integral=0
        candidate=max(-self.integral_limit,min(self.integral_limit,self.integral+rate_error*dt))
        raw_out=2*self.kp*rate_error+self.ki*candidate
        if not ((raw_out>=1 and rate_error>0) or (raw_out<=-1 and rate_error<0)):self.integral=candidate
        bounded=max(-1,min(1,raw_out));step=self.slew*dt
        self.output=max(self.output-step,min(self.output+step,bounded))
        return self.output
