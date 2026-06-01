package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"strings"
	"time"

	"github.com/alecthomas/kong"
)

type cli struct {
	Send    sendCmd    `cmd:"" help:"Send CoT events to TAK."`
	Receive receiveCmd `cmd:"" help:"Receive CoT events from TAK (prints to stdout)."`
}

type tlsFlags struct {
	Endpoint   string        `help:"TAK TLS endpoint (host:port)." default:"localhost:8089"`
	ServerName string        `help:"TLS server name (SNI). Defaults to host part of endpoint."`
	CAFile     string        `help:"CA bundle PEM used to verify the TAK server certificate." required:"" type:"path"`
	CertFile   string        `help:"Client certificate PEM." required:"" type:"path"`
	KeyFile    string        `help:"Client private key PEM (unencrypted)." required:"" type:"path"`
	Timeout    time.Duration `help:"Dial timeout." default:"10s"`
}

type sendCmd struct {
	TLS tlsFlags `embed:"" prefix:"tls-"`

	UID      string `help:"CoT UID (stable per tracked object)." default:"go-sender"`
	Callsign string `help:"Displayed callsign." default:"go-sender"`
	Type     string `help:"CoT type." default:"a-f-G-U-C"`
	How      string `help:"CoT how." default:"m-g"`

	Lat float64 `help:"Latitude." required:""`
	Lon float64 `help:"Longitude." required:""`
	Hae float64 `help:"Height above ellipsoid (meters)." default:"0"`
	Ce  float64 `help:"Circular error (meters)." default:"15"`
	Le  float64 `help:"Linear error (meters)." default:"15"`

	Course  float64 `help:"Course degrees (optional)." default:"0"`
	Speed   float64 `help:"Speed m/s (optional)." default:"0"`
	Battery int     `help:"Battery percent (optional)." default:"0"`

	Interval time.Duration `help:"How often to send updates." default:"15s"`
	Stale    time.Duration `help:"How far in the future the event should go stale." default:"60s"`
	Count    int           `help:"Number of events to send (0 = forever)." default:"0"`
}

type receiveCmd struct {
	TLS tlsFlags `embed:"" prefix:"tls-"`
	Raw bool     `help:"Print raw bytes instead of decoding framed </event> messages."`
}

func main() {
	var c cli
	bg := context.Background()
	ctx := kong.Parse(
		&c,
		kong.Name("takcli"),
		kong.Description("Minimal TAK CoT sender/receiver."),
		kong.BindTo(bg, (*context.Context)(nil)),
	)
	ctx.FatalIfErrorf(ctx.Run())
}

func (c sendCmd) Run(ctx context.Context) error {
	conn, err := dialTAK(ctx, c.TLS)
	if err != nil {
		return err
	}
	defer conn.Close()

	sent := 0
	for {
		now := time.Now().UTC()
		e := newCOTEvent(now, c)
		b, err := xml.Marshal(e)
		if err != nil {
			return fmt.Errorf("marshal CoT: %w", err)
		}
		b = append(b, '\n')
		if _, err := conn.Write(b); err != nil {
			return fmt.Errorf("write: %w", err)
		}
		sent++
		if c.Count > 0 && sent >= c.Count {
			return nil
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(c.Interval):
		}
	}
}

func (c receiveCmd) Run(ctx context.Context) error {
	conn, err := dialTAK(ctx, c.TLS)
	if err != nil {
		return err
	}
	defer conn.Close()

	if c.Raw {
		_, err := io.Copy(os.Stdout, conn)
		return err
	}
	return readAndFrameEvents(ctx, conn, os.Stdout)
}

func dialTAK(ctx context.Context, f tlsFlags) (net.Conn, error) {
	serverName := f.ServerName
	if serverName == "" {
		host, _, err := net.SplitHostPort(f.Endpoint)
		if err != nil {
			return nil, fmt.Errorf("invalid endpoint %q: %w", f.Endpoint, err)
		}
		serverName = host
	}

	caPEM, err := os.ReadFile(f.CAFile)
	if err != nil {
		return nil, fmt.Errorf("read CA file: %w", err)
	}
	roots := x509.NewCertPool()
	if !roots.AppendCertsFromPEM(caPEM) {
		return nil, fmt.Errorf("parse CA file: no certs found in %q", f.CAFile)
	}

	cert, err := loadClientCert(f.CertFile, f.KeyFile)
	if err != nil {
		return nil, err
	}

	config := &tls.Config{
		MinVersion:   tls.VersionTLS12,
		RootCAs:      roots,
		ServerName:   serverName,
		Certificates: []tls.Certificate{cert},
	}

	d := &net.Dialer{Timeout: f.Timeout}
	conn, err := tls.DialWithDialer(d, "tcp", f.Endpoint, config)
	if err != nil {
		return nil, fmt.Errorf("tls dial %q: %w", f.Endpoint, err)
	}
	return conn, nil
}

func loadClientCert(certFile, keyFile string) (tls.Certificate, error) {
	certPEM, err := os.ReadFile(certFile)
	if err != nil {
		return tls.Certificate{}, fmt.Errorf("read client cert: %w", err)
	}
	keyPEM, err := os.ReadFile(keyFile)
	if err != nil {
		return tls.Certificate{}, fmt.Errorf("read client key: %w", err)
	}

	c, err := tls.X509KeyPair(certPEM, keyPEM)
	if err != nil {
		return tls.Certificate{}, fmt.Errorf("load client keypair (expected unencrypted PEM key): %w", err)
	}
	return c, nil
}

type cotEvent struct {
	XMLName xml.Name  `xml:"event"`
	Version string    `xml:"version,attr"`
	UID     string    `xml:"uid,attr"`
	Type    string    `xml:"type,attr"`
	Time    string    `xml:"time,attr"`
	Start   string    `xml:"start,attr"`
	Stale   string    `xml:"stale,attr"`
	How     string    `xml:"how,attr"`
	Point   cotPoint  `xml:"point"`
	Detail  cotDetail `xml:"detail"`
}

type cotPoint struct {
	Lat float64 `xml:"lat,attr"`
	Lon float64 `xml:"lon,attr"`
	Hae float64 `xml:"hae,attr"`
	Ce  float64 `xml:"ce,attr"`
	Le  float64 `xml:"le,attr"`
}

type cotDetail struct {
	Contact cotContact `xml:"contact"`
	Status  *cotStatus `xml:"status,omitempty"`
	Track   *cotTrack  `xml:"track,omitempty"`
}

type cotContact struct {
	Callsign string `xml:"callsign,attr"`
}

type cotStatus struct {
	Battery int `xml:"battery,attr"`
}

type cotTrack struct {
	Course float64 `xml:"course,attr"`
	Speed  float64 `xml:"speed,attr"`
}

func newCOTEvent(now time.Time, c sendCmd) cotEvent {
	stale := now.Add(c.Stale)
	var status *cotStatus
	if c.Battery > 0 {
		status = &cotStatus{Battery: c.Battery}
	}
	var track *cotTrack
	if c.Course != 0 || c.Speed != 0 {
		track = &cotTrack{Course: c.Course, Speed: c.Speed}
	}
	return cotEvent{
		Version: "2.0",
		UID:     c.UID,
		Type:    c.Type,
		How:     c.How,
		Time:    now.Format(time.RFC3339),
		Start:   now.Format(time.RFC3339),
		Stale:   stale.Format(time.RFC3339),
		Point: cotPoint{
			Lat: c.Lat,
			Lon: c.Lon,
			Hae: c.Hae,
			Ce:  c.Ce,
			Le:  c.Le,
		},
		Detail: cotDetail{
			Contact: cotContact{Callsign: c.Callsign},
			Status:  status,
			Track:   track,
		},
	}
}

func readAndFrameEvents(ctx context.Context, r io.Reader, w io.Writer) error {
	br := bufio.NewReaderSize(r, 64*1024)
	var buf bytes.Buffer
	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		default:
		}
		chunk, err := br.ReadBytes('>')
		if len(chunk) > 0 {
			buf.Write(chunk)
			for {
				b := buf.Bytes()
				idx := bytes.Index(b, []byte("</event>"))
				if idx < 0 {
					break
				}
				end := idx + len("</event>")
				event := strings.TrimSpace(string(b[:end]))
				if _, werr := fmt.Fprintln(w, event); werr != nil {
					return werr
				}
				buf.Next(end)
			}
		}
		if err != nil {
			if errors.Is(err, io.EOF) {
				return nil
			}
			return err
		}
	}
}
